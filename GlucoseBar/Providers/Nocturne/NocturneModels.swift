//
//  NocturneModels.swift
//  GlucoseBar
//
//  Shared data contract for the native Nocturne v4 provider.
//
//  This file is the seam every other unit compiles against: the OAuth unit
//  produces `NocturneCredentials` and vends access tokens through
//  `NocturneTokenProvider`, the API unit consumes that provider, and the wiring
//  unit stores the credentials. Keep the signatures here stable.
//

import Foundation

/// The credentials one Nocturne tenant needs, as stored by the app.
///
/// This is one record on purpose: the access token, its rotating refresh token
/// and the expiry they share are written in a single store call, so a refresh
/// can never leave a new access token next to the refresh token it replaced.
struct NocturneCredentials: Sendable, Equatable {
    /// Bearer token for `GET /api/v4/...`.
    var accessToken: String
    /// Rotating refresh token. Absent only for credentials saved before the
    /// first refresh, or when a tenant did not issue one.
    var refreshToken: String?
    /// Expiry of `accessToken`. Compared against the local clock with a skew
    /// margin by the token provider; never sent on the wire.
    var expiresAt: Date
    /// Public OAuth client id, issued once by `POST /api/oauth/register`.
    var clientId: String
    /// Tenant root, e.g. `https://nocturne.example.com`. No trailing slash.
    var tenantURL: String
}

extension NocturneCredentials {
    /// Seconds of headroom kept on top of a token that is technically still
    /// valid: a request that starts two seconds before expiry would otherwise
    /// arrive after it.
    static let expirySafetyMargin: TimeInterval = 60

    /// Whether the access token can be handed out without refreshing first.
    func hasUsableAccessToken(at date: Date = Date(), margin: TimeInterval = NocturneCredentials.expirySafetyMargin) -> Bool {
        expiresAt.timeIntervalSince(date) > margin
    }

    /// A copy with a rotated token pair. Used by the refresh path so the record
    /// is rebuilt in one place rather than at each call site.
    func rotated(accessToken: String, refreshToken: String?, expiresAt: Date) -> NocturneCredentials {
        NocturneCredentials(
            accessToken: accessToken,
            // A tenant that does not rotate keeps the refresh token it gave us.
            refreshToken: refreshToken ?? self.refreshToken,
            expiresAt: expiresAt,
            clientId: clientId,
            tenantURL: tenantURL
        )
    }
}

/// The public OAuth client registered against one tenant.
///
/// Registration is dynamic and anonymous (`POST /api/oauth/register`), and the
/// id is the same for every sign-in against that host, so it is stored once and
/// reused rather than requested on each sign-in. It is a credential-adjacent
/// identifier: never logged, never shown in the UI.
struct NocturneClientRegistration: Sendable, Equatable {
    /// Normalized tenant root, matching `NocturneCredentials.tenantURL`.
    let tenantURL: String
    let clientId: String
}

/// Supplies a currently valid bearer token, refreshing in the background when
/// needed. Implemented by the OAuth unit; consumed by the API unit.
protocol NocturneTokenProvider {
    func validAccessToken() async throws -> String
}

/// Where the OAuth unit keeps the credentials and the per-tenant client id.
///
/// Deliberately not `CredentialStoring`: that store is keyed by
/// `CredentialField`, and the Nocturne fields are added by the wiring unit. This
/// protocol is the seam between the two — a single call per record, so a token
/// rotation is one atomic write.
///
/// The implementation the app runs is backed by `KeychainCredentialStore` (or a
/// fake, in tests); nothing here may be persisted in `UserDefaults`.
protocol NocturneCredentialStoring: Sendable {
    func registration(forTenant tenantURL: String) throws -> NocturneClientRegistration?
    func saveRegistration(_ registration: NocturneClientRegistration) throws
    func credentials(forTenant tenantURL: String) throws -> NocturneCredentials?
    func saveCredentials(_ credentials: NocturneCredentials) throws
    func deleteCredentials(forTenant tenantURL: String) throws
}

/// One HTTP round trip, reduced to what the Nocturne code needs.
///
/// A transport protocol rather than a `URLSession` because the OAuth and API
/// units are tested against stubbed responses, with no network involved.
struct NocturneHTTPResponse: Sendable {
    let status: Int
    let data: Data

    var isSuccess: Bool { (200..<300).contains(status) }
}

protocol NocturneHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> NocturneHTTPResponse
}

/// The shipping transport: `URLSession` with the app's shared configuration.
///
/// No `Origin` header is ever set. The Nocturne device grant derives the
/// verification URL from `Origin` when one is present, which turns a native
/// client's request into a browser flow pointed somewhere other than the
/// tenant.
struct NocturneURLSessionTransport: NocturneHTTPTransport {
    private let session: URLSession

    init(session: URLSession = .appDefault) {
        self.session = session
    }

    func send(_ request: URLRequest) async throws -> NocturneHTTPResponse {
        var request = request
        // Explicit, so nobody "helpfully" adds one later: see the type comment.
        request.setValue(nil, forHTTPHeaderField: "Origin")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NocturneOAuthError.transport("The response was not HTTP.")
        }
        return NocturneHTTPResponse(status: http.statusCode, data: data)
    }
}