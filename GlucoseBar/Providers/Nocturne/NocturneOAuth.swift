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
        case .expired, .refreshRejected, .declined:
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
        case .refreshRejected, .expired:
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
                try storage.saveCredentials(credentials)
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
    func refresh(_ credentials: NocturneCredentials) async throws -> NocturneCredentials {
        guard let refreshToken = credentials.refreshToken else {
            // No refresh token: the session cannot be extended without the user.
            throw NocturneOAuthError.refreshRejected
        }

        let body = Self.formBody([
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", credentials.clientId),
        ])

        do {
            let response = try await send("/api/oauth/token", body: body, contentType: Self.formContentType)
            switch try tokenGrant(from: response) {
            case .tokens(let payload):
                let rotated = credentials.rotated(
                    accessToken: payload.accessToken,
                    refreshToken: payload.refreshToken,
                    expiresAt: expiryDate(for: payload)
                )
                do {
                    // One record, one write: new access token and the refresh
                    // token it replaced land together or not at all.
                    try storage.saveCredentials(rotated)
                } catch {
                    // The session still works for this run; only the next launch
                    // pays for it. Losing the rotated token silently would be
                    // worse, so this is logged loudly without any token value.
                    log("Could not persist the rotated Nocturne refresh token", level: .error)
                }
                log("Refreshed the access token", level: .debug)
                return rotated
            case .pending, .slowDown:
                throw NocturneOAuthError.invalidResponse("token refresh response")
            }
        } catch let error as NocturneOAuthError where error.isDeadGrant {
            // Confirmed dead by the server, so the record is worthless now.
            do {
                try storage.deleteCredentials(forTenant: tenantKey)
            } catch {
                log("Could not clear the dead Nocturne credential record", level: .error)
            }
            throw NocturneOAuthError.refreshRejected
        }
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

    /// Sign-out: revoke best effort, then always clear the local record.
    func signOut(_ credentials: NocturneCredentials?) async {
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

/// Hands out a valid access token, refreshing once when needed.
///
/// Concurrent callers share a single refresh: the first one starts the task, the
/// rest await it. Two racing refreshes would each rotate the refresh token and
/// the loser's token would be immediately dead.
final class NocturneTokenSource: NocturneTokenProvider, @unchecked Sendable {

    private let client: NocturneOAuthClient
    private let storage: any NocturneCredentialStoring
    private let now: @Sendable () -> Date
    private let logger = Logger(subsystem: "tools.t1d.GlucoseBar", category: "nocturne-oauth")

    private let lock = NSLock()
    private var cached: NocturneCredentials?
    private var inFlightRefresh: Task<NocturneCredentials, Error>?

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

        guard let base = snapshot() ?? (try? storage.credentials(forTenant: client.tenantKey)) else {
            throw NocturneOAuthError.notConfigured
        }

        return try await refreshOnce(base)
    }

    /// Forgets the in-memory copy, e.g. after signing out.
    func clearCache() {
        lock.lock()
        defer { lock.unlock() }
        cached = nil
    }

    // MARK: - Single-flight refresh

    private func refreshOnce(_ base: NocturneCredentials) async throws -> NocturneCredentials {
        let task = startOrJoinRefresh(base)

        do {
            let refreshed = try await task.value
            completeRefresh(refreshed)
            return refreshed
        } catch {
            abandonRefresh(error)
            throw error
        }
    }

    /// Returns the in-flight refresh if there is one, otherwise starts it. Only
    /// one Task can exist per token source, so concurrent callers cannot rotate
    /// the refresh token twice.
    private func startOrJoinRefresh(_ base: NocturneCredentials) -> Task<NocturneCredentials, Error> {
        lock.lock()
        defer { lock.unlock() }
        if let inFlightRefresh {
            return inFlightRefresh
        }
        let task = Task { [client, base] in
            try await client.refresh(base)
        }
        inFlightRefresh = task
        return task
    }

    private func completeRefresh(_ refreshed: NocturneCredentials) {
        lock.lock()
        defer { lock.unlock() }
        cached = refreshed
        inFlightRefresh = nil
    }

    private func abandonRefresh(_ error: Error) {
        lock.lock()
        defer { lock.unlock() }
        inFlightRefresh = nil
        if (error as? NocturneOAuthError)?.isDeadGrant == true {
            cached = nil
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