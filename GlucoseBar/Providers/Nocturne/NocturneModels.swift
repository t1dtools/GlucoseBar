//
//  NocturneModels.swift
//  GlucoseBar
//
//  Shared data contract for the native Nocturne v4 provider.
//
//  This file is the seam every other Nocturne unit compiles against: the OAuth
//  unit produces `NocturneCredentials` and vends access tokens through
//  `NocturneTokenProvider`, the API unit consumes that provider, and the wiring
//  unit stores the credentials. Keep the signatures here stable.
//

import Foundation

/// The credentials one Nocturne tenant needs, as stored by the app.
struct NocturneCredentials {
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

/// Supplies a currently valid bearer token, refreshing in the background when
/// needed. Implemented by the OAuth unit; consumed by the API unit.
protocol NocturneTokenProvider {
    func validAccessToken() async throws -> String
}