//
//  NocturneOAuth.swift
//  GlucoseBar
//
//  OAuth for Nocturne: dynamic client registration, the RFC 8628 device grant,
//  rotating refresh, and revocation.
//
//  Everything here talks to documented OAuth endpoints only — `/api/oauth/register`,
//  `/device`, `/token`, `/revoke` — and never to a v4 data endpoint. The access
//  token it produces is what the API unit consumes through `NocturneTokenProvider`.
//
//  Secrets rule for this file: the device code, user code, client id and both
//  tokens may pass through memory but never through a log line or an error
//  description. Logs carry method, path, status and payload *shape*; user-facing
//  errors carry fixed sentences. `LogRedactor` is the backstop, not the plan.
//

import Foundation
import OSLog

// MARK: - Errors

/// Everything the sign-in flow can fail with, classified for the settings UI.
enum NocturneOAuthError: LocalizedError, Equatable {
    /// No tenant configured, or nothing stored to refresh from.
    case notConfigured
    /// The authorization expired before it was approved.
    case expired
    /// The grant is dead: sign in again. Never a transient failure.
    case refreshRejected
    /// The user signed out while a refresh was still in flight. The refresh result
    /// is discarded rather than written back.
    case sessionEnded
    /// A token request came back with a server-declared error code.
    case declined(code: String?)
    /// Client registration failed with a status code.
    case registrationFailed(status: Int)
    /// An unexpected status with no parseable OAuth error.
    case http(status: Int)
    /// A response did not have the shape we know how to read. The reason names
    /// the payload ("token response"), never its contents.
    case invalidResponse(String)
    /// Below HTTP: no response at all.
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return String(localized: "Nocturne is not set up yet.", comment: "Error when the Nocturne tenant has no stored sign-in")
        case .expired:
            return String(localized: "The sign-in code expired before it was approved. Start again.", comment: "Error when a Nocturne device code expires")
        case .refreshRejected:
            return String(localized: "Nocturne no longer accepts this sign-in. Sign in again to reconnect.", comment: "Error when Nocturne rejects a refresh token")
        case .sessionEnded:
            return String(localized: "Nocturne was signed out.", comment: "Error when a refresh finishes after the user signed out")
        case .declined:
            return String(localized: "Nocturne declined the sign-in request. Start again if that was a mistake.", comment: "Error when Nocturne declines the device grant")
        case .registrationFailed, .http:
            return String(localized: "Nocturne refused the request. Check the tenant address and try again.", comment: "Error when the Nocturne OAuth endpoints return an unexpected status")
        case .invalidResponse:
            return String(localized: "Nocturne's sign-in response was not in a form GlucoseBar understands. This usually means the service changed; check for an app update.", comment: "Error when a Nocturne OAuth response cannot be decoded")
        case .transport:
            return String(localized: "Could not reach Nocturne. Check the address and your connection.", comment: "Error when the Nocturne host cannot be reached")
        }
    }

    /// How the provider layer should report this to the UI.
    var issueKind: ProviderIssueKind {
        switch self {
        case .notConfigured:
            return .configuration
        case .expired, .refreshRejected, .sessionEnded, .declined:
            return .credentials
        case .registrationFailed(let status):
            return (400..<500).contains(status) ? .apiChange : .transient
        case .http(let status):
            if status == 401 || status == 403 { return .credentials }
            return (400..<500).contains(status) ? .apiChange : .transient
        case .invalidResponse:
            return .apiChange
        case .transport:
            return .transient
        }
    }

    /// True when the server said this grant is gone for good. Only then is the
    /// stored credential record deleted; a 5xx or a timeout leaves it alone.
    var isDeadGrant: Bool {
        switch self {
        case .refreshRejected, .expired, .sessionEnded:
            return true
        case .declined(let code):
            return code.map(Self.deadGrantCodes.contains) ?? false
        default:
            return false
        }
    }

    private static let deadGrantCodes: Set<String> = [
        "invalid_grant", "invalid_token", "expired_token",
    ]
}

// MARK: - Device authorization

/// One in-flight device authorization, as the settings UI needs it.
///
/// `deviceCode` and `clientId` are here only because the poll needs them; the UI
/// shows `userCode` and opens `approvalURL`.
struct NocturneDeviceAuthorization: Sendable, Equatable {
    /// Exchangeable for tokens. Never displayed, never logged.
    let deviceCode: String
    /// Public client id used for this grant. Never displayed, never logged.
    let clientId: String
    /// The code the user types or compares on the approval page.
    let userCode: String
    /// Where to approve, without the code prefilled.
    let verificationURI: URL
    /// Where to approve, with the code prefilled. Preferred when present.
    let verificationURIComplete: URL?
    /// When the device code stops being redeemable.
    let expiresAt: Date
    /// Minimum seconds between token polls, as the server asked.
    let interval: TimeInterval

    /// The page to open for the user.
    var approvalURL: URL {
        verificationURIComplete ?? verificationURI
    }

    func hasExpired(at date: Date = Date()) -> Bool {
        date >= expiresAt
    }
}

// MARK: - Session lifecycle

extension Notification.Name {
    /// Posted when a stored grant is confirmed dead, so the settings UI can stop
    /// claiming the user is signed in. The object is the tenant key.
    static let nocturneSessionEnded = Notification.Name("GlucoseBar.nocturneSessionEnded")
}

/// Process-wide refresh coordination for one tenant.
///
/// The app builds a fresh `NocturneTokenSource` every time it constructs the
/// provider, and another for Test Connection, so a guard on the source object
/// cannot stop two of them from sending the same rotating refresh token — and the
/// loser's `invalid_grant` would delete the record the winner just rotated. One
/// in-flight refresh and one sign-out generation per tenant is the only scope
/// that holds.
///
/// Also cancels in-flight work on sign-out and bumps a generation counter, so a
/// refresh that lands afterwards is discarded instead of resurrecting the record.
final class NocturneRefreshGate: @unchecked Sendable {

    static let shared = NocturneRefreshGate()

    private struct Entry {
        let id: UUID
        let task: Task<NocturneCredentials, Error>
    }

    private let lock = NSLock()
    private var inFlight: [String: Entry] = [:]
    private var generations: [String: Int] = [:]

    /// Returns the running refresh for `key`, starting `makeTask` if there is
    /// none. The returned id must be passed to `finish(_:id:)`.
    func startOrJoin(
        key: String,
        makeTask: () -> Task<NocturneCredentials, Error>
    ) -> (id: UUID, task: Task<NocturneCredentials, Error>) {
        lock.lock()
        defer { lock.unlock() }
        if let existing = inFlight[key] {
            return (existing.id, existing.task)
        }
        let entry = Entry(id: UUID(), task: makeTask())
        inFlight[key] = entry
        return (entry.id, entry.task)
    }

    func finish(key: String, id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        // Only clear the entry this call owns: a newer refresh may already hold the
        // slot.
        if inFlight[key]?.id == id {
            inFlight.removeValue(forKey: key)
        }
    }

    /// The generation a refresh started in. Compared before persisting its result.
    func generation(for key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return generations[key, default: 0]
    }

    func isCurrent(key: String, generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generations[key, default: 0] == generation
    }

    /// Runs `write` only if no sign-out landed since `generation`, with the check
    /// and the write in one critical section.
    ///
    /// `isCurrent` followed by a write is check-then-act: a sign-out between the
    /// two would leave a record behind that the user has already deleted. Holding
    /// the lock across both closes that window. Returns `false` when the session
    /// ended, so the caller can drop the result instead of reporting it as saved.
    func commitIfCurrent(key: String, generation: Int, _ write: () throws -> Void) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generations[key, default: 0] == generation else { return false }
        try write()
        return true
    }

    /// Sign-out: cancel anything in flight for this tenant and make every refresh
    /// that started before now stale.
    func endSession(for key: String) {
        lock.lock()
        defer { lock.unlock() }
        generations[key, default: 0] += 1
        inFlight[key]?.task.cancel()
        inFlight.removeValue(forKey: key)
    }
}

// MARK: - Client

/// The OAuth client for one tenant.
///
/// A value type with an injected transport, clock and sleep, so the state
/// machine can be driven deterministically in tests with no network and no
/// wall-clock waiting.
struct NocturneOAuthClient: Sendable {

    /// The scopes GlucoseBar asks for: readings and the treatment/devices data
    /// the chart uses. Requested at registration and again at the device grant.
    static let scope = "glucose.read devices.read treatments.read"

    /// RFC 8628 grant type for the device flow.
    static let deviceGrantType = "urn:ietf:params:oauth:grant-type:device_code"

    private static let clientName = "GlucoseBar"
    private static let softwareID = "tools.t1d.glucosebar"
    private static let clientURI = "https://github.com/t1dtools/GlucoseBar"

    /// Tenant root, normalized: scheme + host + port, no trailing slash.
    let tenantURL: URL
    /// The storage key for this tenant, matching `NocturneCredentials.tenantURL`.
    let tenantKey: String

    private let transport: any NocturneHTTPTransport
    private let storage: any NocturneCredentialStoring
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let logger = Logger(subsystem: "tools.t1d.GlucoseBar", category: "nocturne-oauth")

    init(
        tenantURL: URL,
        transport: any NocturneHTTPTransport = NocturneURLSessionTransport(),
        storage: any NocturneCredentialStoring,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        let normalized = Self.normalizedRoot(tenantURL)
        self.tenantURL = normalized
        self.tenantKey = normalized.absoluteString
        self.transport = transport
        self.storage = storage
        self.now = now
        self.sleep = sleep
    }

    // MARK: Registration

    /// Returns this tenant's client id, registering one only the first time.
    ///
    /// Registration is anonymous and dynamic, and the resulting id is stable for
    /// the host, so it lives in the credential store next to the tokens rather
    /// than being requested on every sign-in.
    @discardableResult
    func registerClient() async throws -> String {
        if let existing = try storage.registration(forTenant: tenantKey) {
            return existing.clientId
        }

        struct Request: Encodable {
            let clientName: String
            let softwareID: String
            let clientURI: String
            let scope: String

            enum CodingKeys: String, CodingKey {
                case clientName = "client_name"
                case softwareID = "software_id"
                case clientURI = "client_uri"
                case scope
            }
        }

        let body: Data
        do {
            let encoder = JSONEncoder()
            // `\/` is legal JSON but noise on the wire; the tenant's parser does
            // not care either way.
            encoder.outputFormatting = [.withoutEscapingSlashes]
            body = try encoder.encode(Request(
                clientName: Self.clientName,
                softwareID: Self.softwareID,
                clientURI: Self.clientURI,
                scope: Self.scope
            ))
        } catch {
            // Static, hand-built values: this cannot fail in practice.
            throw NocturneOAuthError.invalidResponse("registration request")
        }

        let response = try await send("/api/oauth/register", body: body, contentType: "application/json")
        guard response.isSuccess else {
            throw NocturneOAuthError.registrationFailed(status: response.status)
        }

        let payload: RegisteredClient
        do {
            payload = try Self.decoder().decode(RegisteredClient.self, from: response.data)
        } catch {
            throw NocturneOAuthError.invalidResponse("registration response")
        }
        guard !payload.clientID.isEmpty else {
            throw NocturneOAuthError.invalidResponse("registration response")
        }

        // A registration we fail to persist still works for this session; the
        // next sign-in simply registers again, so this is logged and tolerated.
        do {
            try storage.saveRegistration(NocturneClientRegistration(tenantURL: tenantKey, clientId: payload.clientID))
        } catch {
            log("Could not persist the Nocturne client registration", level: .error)
        }

        log("Registered with the tenant", level: .info)
        return payload.clientID
    }

    // MARK: Device grant

    /// Starts a device authorization: the value the UI shows, and everything the
    /// poll needs.
    func startDeviceAuthorization() async throws -> NocturneDeviceAuthorization {
        let clientId = try await registerClient()

        let body = Self.formBody([
            ("client_id", clientId),
            ("scope", Self.scope),
        ])
        let response = try await send("/api/oauth/device", body: body, contentType: Self.formContentType)
        guard response.isSuccess else {
            throw NocturneOAuthError.http(status: response.status)
        }

        let payload: DeviceAuthorizationPayload
        do {
            payload = try Self.decoder().decode(DeviceAuthorizationPayload.self, from: response.data)
        } catch {
            throw NocturneOAuthError.invalidResponse("device authorization response")
        }

        guard let verificationURI = URL(string: payload.verificationURI) else {
            throw NocturneOAuthError.invalidResponse("device authorization response")
        }
        let completeURI = payload.verificationURIComplete.flatMap(URL.init(string:))
        let lifetime = max(payload.expiresIn, 0)
        let interval = max(payload.interval ?? 5, 1)

        return NocturneDeviceAuthorization(
            deviceCode: payload.deviceCode,
            clientId: clientId,
            userCode: payload.userCode,
            verificationURI: verificationURI,
            verificationURIComplete: completeURI,
            expiresAt: now().addingTimeInterval(lifetime),
            interval: interval
        )
    }

    /// Polls the token endpoint until the grant is approved, declined, or the
    /// device code expires.
    ///
    /// `authorization_pending` means keep waiting; `slow_down` widens the
    /// interval by five seconds for the rest of this authorization, as RFC 8628
    /// requires. Everything else is terminal.
    func pollForTokens(_ authorization: NocturneDeviceAuthorization) async throws -> NocturneCredentials {
        var interval = max(authorization.interval, 1)
        // The poll started in this session; a response that lands after the user
        // cancelled belongs to a session that no longer exists.
        let generation = NocturneRefreshGate.shared.generation(for: tenantKey)

        while true {
            if authorization.hasExpired(at: now()) {
                throw NocturneOAuthError.expired
            }

            let body = Self.formBody([
                ("grant_type", Self.deviceGrantType),
                ("device_code", authorization.deviceCode),
                ("client_id", authorization.clientId),
            ])
            let response = try await send("/api/oauth/token", body: body, contentType: Self.formContentType)

            switch try tokenGrant(from: response) {
            case .tokens(let payload):
                let credentials = makeCredentials(from: payload, clientId: authorization.clientId)
                // A Cancel only stops the loop; a response already in flight still
                // arrives here. Discard it the way sign-out discards a refresh, so
                // the user is not signed in by the request they cancelled.
                guard !Task.isCancelled else { throw NocturneOAuthError.sessionEnded }
                let committed = try NocturneRefreshGate.shared.commitIfCurrent(key: tenantKey, generation: generation) {
                    try storage.saveCredentials(credentials)
                }
                guard committed else { throw NocturneOAuthError.sessionEnded }
                log("Device grant approved", level: .info)
                return credentials
            case .pending:
                try await pause(interval)
            case .slowDown:
                interval += 5
                log("Tenant asked us to slow down; polling every \(Int(interval))s", level: .debug)
                try await pause(interval)
            }
        }
    }

    // MARK: Refresh

    /// Rotates the token pair. The returned refresh token replaces the stored
    /// one in a single write; a rejected refresh is a dead grant, and only then
    /// is the stored record removed.
    ///
    /// `fallback` is the in-memory pair this source still holds, if any. It is
    /// only consulted after the stored pair is rejected once: a rotation that
    /// failed to persist leaves the store with the superseded token while the
    /// live one exists only in memory, and that must not be read as a dead grant.
    func refresh(_ credentials: NocturneCredentials, fallback: NocturneCredentials? = nil) async throws -> NocturneCredentials {
        // One refresh per tenant across every token source in the process.
        let generation = NocturneRefreshGate.shared.generation(for: tenantKey)
        let (id, task) = NocturneRefreshGate.shared.startOrJoin(key: tenantKey) { [self] in
            Task { try await performRefresh(credentials, generation: generation, fallback: fallback) }
        }
        defer { NocturneRefreshGate.shared.finish(key: tenantKey, id: id) }
        return try await task.value
    }

    /// The network half of a refresh. Not called directly: `refresh` gates it.
    private func performRefresh(
        _ credentials: NocturneCredentials,
        generation: Int,
        fallback: NocturneCredentials?
    ) async throws -> NocturneCredentials {
        do {
            return try await rotate(credentials, generation: generation)
        } catch let error as NocturneOAuthError where error.isDeadGrant && error != .sessionEnded {
            // The rejection is only conclusive for a pair the tenant should still
            // accept. A different pair in memory is one whose rotation never made
            // it to the keychain; try it once before calling the grant dead.
            guard let fallback, fallback.refreshToken != credentials.refreshToken else {
                return try concludeDeadGrant(generation)
            }
            log("Retrying the Nocturne refresh from the in-memory pair", level: .info)
            do {
                return try await rotate(fallback, generation: generation)
            } catch let retryError as NocturneOAuthError where retryError.isDeadGrant && retryError != .sessionEnded {
                return try concludeDeadGrant(generation)
            }
        }
    }

    /// One rotation attempt: send a refresh token and write the rotated pair.
    private func rotate(_ credentials: NocturneCredentials, generation: Int) async throws -> NocturneCredentials {
        guard let refreshToken = credentials.refreshToken else {
            // No refresh token: the session cannot be extended without the user.
            throw NocturneOAuthError.refreshRejected
        }

        let body = Self.formBody([
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", credentials.clientId),
        ])

        let response = try await send("/api/oauth/token", body: body, contentType: Self.formContentType)
        switch try tokenGrant(from: response) {
        case .tokens(let payload):
            let rotated = credentials.rotated(
                accessToken: payload.accessToken,
                refreshToken: payload.refreshToken,
                expiresAt: expiryDate(for: payload)
            )
            // One record, one write: new access token and the refresh token it
            // replaced land together or not at all. The gate holds its lock across
            // the liveness check and the write, so a sign-out cannot land in a gap
            // between the two and be overwritten.
            let committed: Bool?
            do {
                committed = try NocturneRefreshGate.shared.commitIfCurrent(key: tenantKey, generation: generation) {
                    try storage.saveCredentials(rotated)
                }
            } catch {
                // The session still works for this run; only the next launch pays
                // for it. Losing the rotated token silently would be worse, so this
                // is logged loudly without any token value.
                log("Could not persist the rotated Nocturne refresh token", level: .error)
                committed = nil
            }
            // A sign-out that landed while this request was in flight wins: writing
            // the rotated pair would sign the user back in with a refresh token the
            // tenant never revoked.
            if committed == false {
                throw NocturneOAuthError.sessionEnded
            }
            log("Refreshed the access token", level: .debug)
            return rotated
        case .pending, .slowDown:
            throw NocturneOAuthError.invalidResponse("token refresh response")
        }
    }

    /// The grant is dead: drop the record and tell the UI, both through the gate so
    /// the file has one commit idiom. Always throws — the caller returns from it.
    private func concludeDeadGrant(_ generation: Int) throws -> NocturneCredentials {
        let cleared: Bool
        do {
            cleared = try NocturneRefreshGate.shared.commitIfCurrent(key: tenantKey, generation: generation) {
                try storage.deleteCredentials(forTenant: tenantKey)
            }
        } catch {
            // Only the local cleanup failed; the grant is still worthless.
            log("Could not clear the dead Nocturne credential record", level: .error)
            NotificationCenter.default.post(name: .nocturneSessionEnded, object: tenantKey)
            throw NocturneOAuthError.refreshRejected
        }
        guard cleared else {
            // Signed out while this request was in flight: nothing to clear and
            // nothing to report.
            throw NocturneOAuthError.sessionEnded
        }
        NotificationCenter.default.post(name: .nocturneSessionEnded, object: tenantKey)
        throw NocturneOAuthError.refreshRejected
    }

    // MARK: Revocation

    /// Revokes the grant at the tenant, best effort.
    ///
    /// Called on sign-out; failures are logged and ignored, because the user is
    /// signed out locally either way.
    func revoke(_ credentials: NocturneCredentials) async {
        let token: String
        let hint: String
        if let refreshToken = credentials.refreshToken {
            token = refreshToken
            hint = "refresh_token"
        } else {
            token = credentials.accessToken
            hint = "access_token"
        }

        let body = Self.formBody([
            ("token", token),
            ("token_type_hint", hint),
            ("client_id", credentials.clientId),
        ])

        do {
            let response = try await send("/api/oauth/revoke", body: body, contentType: Self.formContentType)
            if response.isSuccess {
                log("Revoked the grant at the tenant", level: .info)
            } else {
                log("Tenant refused the revocation with status \(response.status)", level: .error)
            }
        } catch {
            log("Could not reach the tenant to revoke the grant", level: .error)
        }
    }

    /// Ends the session before any network work: cancels a refresh that is in
    /// flight so its result is discarded, and makes every earlier generation stale.
    func invalidateSession() {
        NocturneRefreshGate.shared.endSession(for: tenantKey)
    }

    /// Sign-out: revoke best effort, then always clear the local record. The
    /// session is invalidated first, so a refresh that completes afterwards cannot
    /// write the record back.
    func signOut(_ credentials: NocturneCredentials?) async {
        invalidateSession()
        if let credentials {
            await revoke(credentials)
        }
        do {
            try storage.deleteCredentials(forTenant: tenantKey)
        } catch {
            log("Could not clear the Nocturne credential record", level: .error)
        }
    }

    /// Whatever is currently stored for this tenant, for the settings screen and
    /// the token provider's cold start.
    func storedCredentials() throws -> NocturneCredentials? {
        try storage.credentials(forTenant: tenantKey)
    }

    // MARK: Token responses

    private enum TokenGrant {
        case tokens(TokenPayload)
        case pending
        case slowDown
    }

    private func tokenGrant(from response: NocturneHTTPResponse) throws -> TokenGrant {
        let decoder = Self.decoder()

        if response.isSuccess,
           let payload = try? decoder.decode(TokenPayload.self, from: response.data),
           !payload.accessToken.isEmpty {
            return .tokens(payload)
        }

        if let payload = try? decoder.decode(OAuthErrorPayload.self, from: response.data),
           let code = payload.error {
            switch code {
            case "authorization_pending":
                return .pending
            case "slow_down":
                return .slowDown
            case "expired_token":
                throw NocturneOAuthError.expired
            case "access_denied":
                throw NocturneOAuthError.declined(code: code)
            default:
                // Known codes are identifiers, safe to log; anything else is
                // reported as "unrecognized" so a hostile body cannot smuggle a
                // value into the log through this path.
                let safe = Self.knownErrorCodes.contains(code) ? code : "an unrecognized error code"
                log("Token endpoint returned \(safe)", level: .error)
                throw NocturneOAuthError.declined(code: code)
            }
        }

        if !response.isSuccess {
            throw NocturneOAuthError.http(status: response.status)
        }
        throw NocturneOAuthError.invalidResponse("token response")
    }

    private func makeCredentials(from payload: TokenPayload, clientId: String) -> NocturneCredentials {
        NocturneCredentials(
            accessToken: payload.accessToken,
            refreshToken: payload.refreshToken,
            expiresAt: expiryDate(for: payload),
            clientId: clientId,
            tenantURL: tenantKey
        )
    }

    private func expiryDate(for payload: TokenPayload) -> Date {
        guard let lifetime = payload.expiresIn else {
            // Not assumed to be impossible, just unknown: the API layer retries
            // once after a 401, so a wrong guess costs one extra round trip.
            log("Token response carried no expires_in; assuming 3600s", level: .error)
            return now().addingTimeInterval(3600)
        }
        return now().addingTimeInterval(max(lifetime, 0))
    }

    // MARK: Transport

    private func send(_ path: String, body: Data, contentType: String) async throws -> NocturneHTTPResponse {
        guard let url = URL(string: path, relativeTo: tenantURL) else {
            throw NocturneOAuthError.invalidResponse("request URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(nil, forHTTPHeaderField: "Origin")

        let response: NocturneHTTPResponse
        do {
            response = try await transport.send(request)
        } catch let error as NocturneOAuthError {
            throw error
        } catch let error as URLError {
            log("POST \(path) failed below HTTP: \(error.code.rawValue)", level: .error)
            throw NocturneOAuthError.transport(error.localizedDescription)
        } catch {
            log("POST \(path) failed below HTTP", level: .error)
            throw NocturneOAuthError.transport(error.localizedDescription)
        }

        // Method, path and status only. The body of every request here contains
        // a device code, a refresh token or a client id, and responses contain
        // fresh tokens, so only the shape is ever logged.
        log("POST \(path) -> \(response.status), \(LogRedactor.payloadShape(of: response.data))",
            level: response.isSuccess ? .debug : .error)
        return response
    }

    // MARK: Helpers

    private static let formContentType = "application/x-www-form-urlencoded"

    private func pause(_ seconds: TimeInterval) async throws {
        try await sleep(seconds)
    }

    private static func normalizedRoot(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.query = nil
        components.fragment = nil
        if components.path == "/" {
            components.path = ""
        }
        return components.url ?? url
    }

    private static func decoder() -> JSONDecoder {
        JSONDecoder()
    }

    private static let formAllowed: CharacterSet = {
        var allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        allowed.insert(charactersIn: "-._~")
        return allowed
    }()

    private static func formBody(_ pairs: [(String, String)]) -> Data {
        let encoded = pairs.map { key, value in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? key
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? ""
            return "\(encodedKey)=\(encodedValue)"
        }
        return Data(encoded.joined(separator: "&").utf8)
    }

    private static let knownErrorCodes: Set<String> = [
        "authorization_pending", "slow_down", "access_denied", "expired_token",
        "invalid_grant", "invalid_token", "invalid_request", "invalid_client",
        "invalid_scope", "unsupported_grant_type", "unauthorized_client",
        "temporarily_unavailable", "server_error",
    ]

    private func log(_ message: String, level: OSLogType = .default) {
        logger.dlog(message, category: "nocturne-oauth", level: level)
    }
}

// MARK: - Wire payloads

private struct RegisteredClient: Decodable {
    let clientID: String

    enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
    }
}

private struct DeviceAuthorizationPayload: Decodable {
    let deviceCode: String
    let userCode: String
    let verificationURI: String
    let verificationURIComplete: String?
    let expiresIn: Double
    let interval: Double?

    enum CodingKeys: String, CodingKey {
        case deviceCode = "device_code"
        case userCode = "user_code"
        case verificationURI = "verification_uri"
        case verificationURIComplete = "verification_uri_complete"
        case expiresIn = "expires_in"
        case interval
    }
}

private struct TokenPayload: Decodable {
    let accessToken: String
    let refreshToken: String?
    let expiresIn: Double?
    let tokenType: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case tokenType = "token_type"
    }
}

private struct OAuthErrorPayload: Decodable {
    let error: String?
    let errorDescription: String?

    enum CodingKeys: String, CodingKey {
        case error
        case errorDescription = "error_description"
    }
}

// MARK: - Token provider

/// Hands out a valid access token, refreshing when needed.
///
/// Concurrency is the refresh gate's job, not this object's: the app builds a new
/// source every time it constructs the provider (and another for Test Connection),
/// so an instance-level guard would not stop two sources from rotating the same
/// refresh token.
final class NocturneTokenSource: NocturneTokenProvider, NocturneForcingRefresh, @unchecked Sendable {

    private let client: NocturneOAuthClient
    private let storage: any NocturneCredentialStoring
    private let now: @Sendable () -> Date
    private let logger = Logger(subsystem: "tools.t1d.GlucoseBar", category: "nocturne-oauth")

    private let lock = NSLock()
    private var cached: NocturneCredentials?

    init(
        client: NocturneOAuthClient,
        storage: any NocturneCredentialStoring,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.storage = storage
        self.now = now
    }

    func validAccessToken() async throws -> String {
        try await currentCredentials().accessToken
    }

    /// The stored credentials when they are still usable, otherwise a refreshed
    /// pair. Throws `NocturneOAuthError.notConfigured` when nothing is stored and
    /// `refreshRejected` when the grant is gone.
    func currentCredentials() async throws -> NocturneCredentials {
        if let cached = snapshot(), cached.hasUsableAccessToken(at: now()) {
            return cached
        }

        if let stored = try? storage.credentials(forTenant: client.tenantKey),
           stored.hasUsableAccessToken(at: now()) {
            store(stored)
            return stored
        }

        guard let base = refreshBase() else {
            throw NocturneOAuthError.notConfigured
        }

        return try await refreshOnce(base)
    }

    /// Forces a refresh even when the cached token still looks valid.
    ///
    /// This is what the API client's 401 retry calls: our clock said the token was
    /// good, the server disagreed, so the only useful retry is a rotated token.
    func refreshedAccessToken() async throws -> String {
        guard let base = refreshBase() else {
            throw NocturneOAuthError.notConfigured
        }
        return try await refreshOnce(base).accessToken
    }

    /// The record to rotate from. The stored one wins: another token source for
    /// this tenant (Test Connection, a provider rebuild) may have rotated it since
    /// this object cached its copy, and sending the superseded refresh token would
    /// earn an `invalid_grant` that deletes the store's good record.
    ///
    /// The in-memory copy is the fallback: it is used when the store read throws,
    /// and the client receives it as `fallback` so a rotation that failed to
    /// persist is retried instead of read as a dead grant.
    private func refreshBase() -> NocturneCredentials? {
        do {
            // No record, or one belonging to another tenant: nil, not a reason to
            // trust a cache that cannot be newer than the store.
            return try storage.credentials(forTenant: client.tenantKey)
        } catch {
            return snapshot()
        }
    }

    /// Forgets the in-memory copy, e.g. after signing out.
    func clearCache() {
        lock.lock()
        defer { lock.unlock() }
        cached = nil
    }

    // MARK: - Refresh

    private func refreshOnce(_ base: NocturneCredentials) async throws -> NocturneCredentials {
        do {
            // `snapshot()` is what a failed earlier save left behind: the client
            // only retries from it after the stored pair is rejected.
            let refreshed = try await client.refresh(base, fallback: snapshot())
            store(refreshed)
            return refreshed
        } catch {
            if (error as? NocturneOAuthError)?.isDeadGrant == true {
                clearCache()
            }
            throw error
        }
    }

    private func snapshot() -> NocturneCredentials? {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    private func store(_ credentials: NocturneCredentials) {
        lock.lock()
        defer { lock.unlock() }
        cached = credentials
    }
}
