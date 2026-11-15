//
//  NocturneAPI.swift
//  GlucoseBar
//
//  The v4 read client: one method per endpoint, bearer auth from the OAuth
//  unit's token provider, and every failure classified for the UI.
//
//  Shapes here come from responses recorded against the live instance, not from
//  a tutorial: the paginated envelope has `limit`/`offset` but no `total`,
//  `predicted*Json` is a *string* containing a bare JSON array, and the carb
//  endpoint is `/api/v4/nutrition/carbs` (a bare `/api/v4/nutrition` is a 404).
//

import Foundation
import OSLog

// MARK: - Errors

enum NocturneAPIError: LocalizedError, Equatable {
    /// No tenant, or no stored grant to read with.
    case notConfigured
    /// 401, including once after a refresh: the sign-in is gone.
    case unauthorized
    /// 403: the grant is real but lacks a scope this endpoint needs.
    case forbidden
    /// 404: the tenant address is wrong, or the endpoint moved.
    case notFound
    /// 400/422 and friends: the request or the contract is wrong.
    case badRequest(status: Int)
    /// 5xx.
    case server(status: Int)
    /// 429.
    case rateLimited
    /// A response did not decode. The detail is a coding path, never a value.
    case decoding(String)
    /// Below HTTP: no response at all.
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return String(localized: "Nocturne is not signed in. Sign in from Settings.", comment: "Error when the Nocturne grant is missing")
        case .unauthorized:
            return String(localized: "Nocturne rejected the sign-in. Sign in again to reconnect.", comment: "Error when Nocturne returns 401 after a refresh")
        case .forbidden:
            return String(localized: "This Nocturne sign-in does not have permission to read that data. Sign in again and approve all requested permissions.", comment: "Error when Nocturne returns 403")
        case .notFound:
            return String(localized: "Nocturne did not find that data. Check the tenant address in Settings.", comment: "Error when Nocturne returns 404")
        case .badRequest, .server, .rateLimited:
            return String(localized: "Nocturne could not complete the request. Trying again shortly.", comment: "Error for a Nocturne HTTP failure that may recover")
        case .decoding:
            return String(localized: "Nocturne's data was not in a form GlucoseBar understands. This usually means the service changed; check for an app update.", comment: "Error when a Nocturne response cannot be decoded")
        case .transport:
            return String(localized: "Could not reach Nocturne. Check the address and your connection.", comment: "Error when the Nocturne host cannot be reached")
        }
    }

    var issueKind: ProviderIssueKind {
        switch self {
        case .notConfigured:
            return .configuration
        case .unauthorized:
            return .credentials
        case .forbidden, .notFound:
            return .configuration
        case .badRequest:
            return .apiChange
        case .server, .rateLimited, .decoding, .transport:
            return .transient
        }
    }
}

// MARK: - Client

/// Reads the v4 endpoints for one tenant.
///
/// Stateless beyond its configuration: it holds no tokens, only a way to get
/// one, so it is safe to construct per fetch.
struct NocturneAPIClient: Sendable {

    static let sensorGlucosePath = "/api/v4/glucose/sensor"
    static let apsSnapshotsPath = "/api/v4/device-status/aps"
    static let pumpSnapshotsPath = "/api/v4/device-status/pump"
    static let bolusesPath = "/api/v4/insulin/boluses"
    static let tempBasalsPath = "/api/v4/insulin/temp-basals"
    static let carbIntakesPath = "/api/v4/nutrition/carbs"

    /// The only sort the endpoints accept besides `timestamp_asc`. Every read here
    /// wants newest first.
    private static let defaultSort = "timestamp_desc"

    let baseURL: URL

    /// `Sendable` is part of the type: the client is used from fetch tasks, and a
    /// bare existential would have to cross an actor boundary as non-Sendable.
    private let tokenProvider: any NocturneTokenProvider & Sendable
    private let transport: any NocturneHTTPTransport
    private let logger = Logger(subsystem: "tools.t1d.GlucoseBar", category: "nocturne-api")

    init(
        baseURL: URL,
        tokenProvider: any NocturneTokenProvider & Sendable,
        transport: any NocturneHTTPTransport = NocturneURLSessionTransport()
    ) {
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.transport = transport
    }

    // MARK: Endpoints

    func sensorGlucose(from: Date? = nil, to: Date? = nil, limit: Int? = nil) async throws -> NocturnePage<SensorGlucose> {
        try await page(Self.sensorGlucosePath, from: from, to: to, limit: limit)
    }

    func apsSnapshots(from: Date? = nil, to: Date? = nil, limit: Int? = nil) async throws -> NocturnePage<ApsSnapshot> {
        try await page(Self.apsSnapshotsPath, from: from, to: to, limit: limit)
    }

    func pumpSnapshots(from: Date? = nil, to: Date? = nil, limit: Int? = nil) async throws -> NocturnePage<PumpSnapshot> {
        try await page(Self.pumpSnapshotsPath, from: from, to: to, limit: limit)
    }

    func boluses(from: Date? = nil, to: Date? = nil, limit: Int? = nil) async throws -> NocturnePage<Bolus> {
        try await page(Self.bolusesPath, from: from, to: to, limit: limit)
    }

    func tempBasals(from: Date? = nil, to: Date? = nil, limit: Int? = nil) async throws -> NocturnePage<TempBasal> {
        try await page(Self.tempBasalsPath, from: from, to: to, limit: limit)
    }

    func carbIntakes(from: Date? = nil, to: Date? = nil, limit: Int? = nil) async throws -> NocturnePage<CarbIntake> {
        try await page(Self.carbIntakesPath, from: from, to: to, limit: limit)
    }

    // MARK: Request pipeline

    private func page<Element: Decodable & Sendable>(
        _ path: String,
        from: Date?,
        to: Date?,
        limit: Int?
    ) async throws -> NocturnePage<Element> {
        var query: [URLQueryItem] = []
        if let from { query.append(URLQueryItem(name: "from", value: NocturneTimestamp.queryString(from))) }
        if let to { query.append(URLQueryItem(name: "to", value: NocturneTimestamp.queryString(to))) }
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        query.append(URLQueryItem(name: "sort", value: Self.defaultSort))

        guard let url = url(path: path, query: query) else {
            throw NocturneAPIError.badRequest(status: 0)
        }

        var response = try await send(url: url, path: path, token: try await accessToken())

        if response.status == 401 {
            // Exactly one retry, with a token that was (or should have been)
            // refreshed. A second 401 means the grant is gone, not that we raced.
            let refreshed = try await refreshedAccessToken()
            response = try await send(url: url, path: path, token: refreshed)
            if response.status == 401 {
                throw NocturneAPIError.unauthorized
            }
        }

        guard response.isSuccess else {
            throw error(for: response.status)
        }

        return try decode(response.data, as: NocturnePage<Element>.self, path: path)
    }

    private func send(url: URL, path: String, token: String) async throws -> NocturneHTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // No Origin header: the device grant builds its verification URL from it,
        // and a native client has no origin to declare.
        request.setValue(nil, forHTTPHeaderField: "Origin")

        let response: NocturneHTTPResponse
        do {
            response = try await transport.send(request)
        } catch let error as NocturneAPIError {
            throw error
        } catch let error as URLError {
            log("GET \(path) failed below HTTP: \(error.code.rawValue)", level: .error)
            throw NocturneAPIError.transport(error.localizedDescription)
        } catch {
            log("GET \(path) failed below HTTP", level: .error)
            throw NocturneAPIError.transport(error.localizedDescription)
        }

        // Path, status and payload shape only. The response carries readings and
        // the request carries a bearer token; neither may be logged.
        log("GET \(path) -> \(response.status), \(LogRedactor.payloadShape(of: response.data))",
            level: response.isSuccess ? .debug : .error)
        return response
    }

    private func url(path: String, query: [URLQueryItem]) -> URL? {
        // `.absoluteURL` matters: `URLComponents` on the relative form keeps the
        // relative path and drops the scheme and host, which produces a request
        // URL that cannot be sent.
        guard let absolute = URL(string: path, relativeTo: baseURL)?.absoluteURL,
              var components = URLComponents(url: absolute, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.queryItems = query.isEmpty ? nil : query
        return components.url
    }

    private func error(for status: Int) -> NocturneAPIError {
        switch status {
        case 401:
            return .unauthorized
        case 403:
            return .forbidden
        case 404:
            return .notFound
        case 429:
            return .rateLimited
        case 400..<500:
            return .badRequest(status: status)
        default:
            return .server(status: status)
        }
    }

    private func decode<T: Decodable>(_ data: Data, as type: T.Type, path: String) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            let summary = Self.decodingSummary(error)
            log("GET \(path) decode failed: \(summary)", level: .error)
            throw NocturneAPIError.decoding(summary)
        }
    }

    // MARK: Tokens

    private func accessToken() async throws -> String {
        do {
            return try await tokenProvider.validAccessToken()
        } catch let error as NocturneOAuthError {
            throw Self.apiError(from: error)
        }
    }

    private func refreshedAccessToken() async throws -> String {
        if let forcing = tokenProvider as? any NocturneForcingRefresh {
            do {
                return try await forcing.refreshedAccessToken()
            } catch let error as NocturneOAuthError {
                throw Self.apiError(from: error)
            }
        }
        // No forcing capability: ask again, which refreshes only if the token has
        // expired by our clock. `NocturneTokenSource` does implement the capability,
        // so the app takes the branch above.
        return try await accessToken()
    }

    private static func apiError(from error: NocturneOAuthError) -> NocturneAPIError {
        switch error {
        case .notConfigured:
            return .notConfigured
        case .refreshRejected, .declined, .expired, .sessionEnded:
            return .unauthorized
        case .transport(let detail):
            return .transport(detail)
        case .invalidResponse(let detail):
            return .decoding(detail)
        case .registrationFailed(let status), .http(let status):
            switch status {
            case 401: return .unauthorized
            case 403: return .forbidden
            case 404: return .notFound
            case 400..<500: return .badRequest(status: status)
            default: return .server(status: status)
            }
        }
    }

    // MARK: Logging

    /// A decoding failure reduced to the coding path and the error kind. A
    /// `DecodingError`'s descriptions can quote the offending value, so they are
    /// never used here.
    private static func decodingSummary(_ error: Error) -> String {
        func path(_ codingPath: [CodingKey]) -> String {
            let joined = codingPath.map(\.stringValue).joined(separator: ".")
            return joined.isEmpty ? "<root>" : joined
        }

        switch error {
        case let DecodingError.keyNotFound(key, context):
            return "missing key '\(key.stringValue)' at \(path(context.codingPath))"
        case let DecodingError.typeMismatch(_, context):
            return "type mismatch at \(path(context.codingPath))"
        case let DecodingError.valueNotFound(_, context):
            return "missing value at \(path(context.codingPath))"
        case let DecodingError.dataCorrupted(context):
            return "not valid JSON at \(path(context.codingPath))"
        default:
            return "unreadable response"
        }
    }

    private func log(_ message: String, level: OSLogType = .default) {
        logger.dlog(message, category: "nocturne-api", level: level)
    }
}
