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
    /// Removes the record only when it belongs to `tenantURL`; a record for another
    /// tenant is left alone.
    func deleteCredentials(forTenant tenantURL: String) throws
    /// Removes whatever record is stored, whichever tenant it belongs to. Used when
    /// the app signs out without knowing the tenant (an unusable address).
    func deleteAllCredentials() throws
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
// MARK: - v4 read models

/// The paginated envelope every v4 list endpoint returns.
///
/// `pagination` carries `limit` and `offset` only — there is no `total` on the
/// wire, so callers that need a count must keep fetching pages.
struct NocturnePage<Element: Decodable & Sendable>: Decodable, Sendable {
    let data: [Element]
    let pagination: NocturnePagination?

    private enum CodingKeys: String, CodingKey {
        case data
        case pagination
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // A tenant with nothing to report may send `data: null` or omit the key
        // rather than sending an empty array; both mean "no rows" and neither is
        // a decoding failure.
        data = try container.decodeIfPresent([Element].self, forKey: .data) ?? []
        pagination = try container.decodeIfPresent(NocturnePagination.self, forKey: .pagination)
    }
}

struct NocturnePagination: Decodable, Sendable, Equatable {
    let limit: Int?
    let offset: Int?
}

/// Epoch-millisecond and ISO-8601 timestamps as the v4 API emits them.
///
/// `mills` is epoch milliseconds and is the reliable field; the ISO string is the
/// fallback, because every record we read carries `mills` but a hand-written
/// record might not.
enum NocturneTimestamp {
    static func date(millis: Int?, iso: String?) -> Date? {
        if let millis {
            return Date(timeIntervalSince1970: Double(millis) / 1000)
        }
        return parse(iso)
    }

    static func parse(_ iso: String?) -> Date? {
        guard let iso, !iso.isEmpty else { return nil }
        // Handles fractional seconds of any length ("…:04.59Z", "…:10.8Z") as
        // well as none.
        return try? Date(iso, strategy: .iso8601)
    }

    /// RFC 3339 in UTC, second precision, which is what the `from`/`to` query
    /// parameters accept.
    static func queryString(_ date: Date) -> String {
        date.formatted(.iso8601)
    }
}

/// The trend arrow, as the wire spells it. Decoding is case-insensitive and
/// space-insensitive so `"Flat"`, `"flat"` and `"NOT COMPUTABLE"` all resolve;
/// anything unrecognized is `nil` rather than a crash or a wrong arrow.
enum NocturneTrend: String, CaseIterable, Sendable {
    case doubleUp = "DoubleUp"
    case singleUp = "SingleUp"
    case fortyFiveUp = "FortyFiveUp"
    case flat = "Flat"
    case fortyFiveDown = "FortyFiveDown"
    case singleDown = "SingleDown"
    case doubleDown = "DoubleDown"
    case notComputable = "NotComputable"
    case rateOutOfRange = "RateOutOfRange"

    init?(wire: String?) {
        guard let wire else { return nil }
        let normalized = wire.lowercased().replacingOccurrences(of: " ", with: "")
        guard let match = Self.allCases.first(where: { $0.rawValue.lowercased() == normalized }) else {
            return nil
        }
        self = match
    }
}

/// One predicted curve. `predicted*Json` arrives as a *string* holding a bare
/// JSON array of mg/dL integers. An array of objects is accepted too, for the
/// shape an AID system other than the probed one might emit; its `value` (or
/// `glucose`) field is what carries the point.
struct NocturneForecast: Sendable, Equatable {
    let values: [Int]
    let start: Date?

    private struct Point: Decodable {
        let value: Double?
        let glucose: Double?

        var number: Double? { value ?? glucose }
    }

    init?(jsonString: String?, start: Date?) {
        guard let jsonString,
              let data = jsonString.data(using: .utf8) else {
            return nil
        }

        if let decoded = try? JSONDecoder().decode([Double].self, from: data) {
            guard !decoded.isEmpty else { return nil }
            self.values = decoded.map { Int($0.rounded()) }
            self.start = start
            return
        }

        if let points = try? JSONDecoder().decode([Point].self, from: data) {
            let decoded = points.compactMap(\.number).map { Int($0.rounded()) }
            guard !decoded.isEmpty else { return nil }
            self.values = decoded
            self.start = start
            return
        }

        return nil
    }

    init?(values: [Int], start: Date?) {
        guard !values.isEmpty else { return nil }
        self.values = values
        self.start = start
    }
}

/// `GET /api/v4/glucose/sensor`.
struct SensorGlucose: Decodable, Sendable, Equatable {
    let id: String?
    let mgdl: Int?
    let mmol: Double?
    /// Both `direction` and `trend` are on the wire and carry the same string.
    let direction: String?
    let trend: String?
    let trendRate: Double?
    let delta: Double?
    let timestamp: String?
    let mills: Int?
    let utcOffset: Int?

    var date: Date? { NocturneTimestamp.date(millis: mills, iso: timestamp) }

    /// mg/dL, from `mgdl` or converted from `mmol` when only that is present.
    var glucoseMgdl: Double? {
        if let mgdl { return Double(mgdl) }
        if let mmol { return mmol * 18.0182 }
        return nil
    }

    var parsedTrend: NocturneTrend? { NocturneTrend(wire: direction ?? trend) }
}

/// `GET /api/v4/device-status/aps`.
struct ApsSnapshot: Decodable, Sendable, Equatable {
    let id: String?
    let aidAlgorithm: String?
    let aidVersion: String?
    let iob: Double?
    let basalIob: Double?
    let bolusIob: Double?
    let cob: Double?
    let currentBg: Int?
    let eventualBg: Int?
    let targetBg: Int?
    let recommendedBolus: Double?
    let sensitivityRatio: Double?
    let enacted: Bool?
    let enactedRate: Double?
    let enactedDuration: Int?
    let enactedBolusVolume: Double?
    let predictedStartTimestamp: String?
    let predictedStartMills: Int?
    /// JSON-encoded arrays of mg/dL, held as strings on the wire.
    let predictedDefaultJson: String?
    let predictedIobJson: String?
    let predictedZtJson: String?
    let predictedCobJson: String?
    let predictedUamJson: String?

    var predictedStart: Date? {
        NocturneTimestamp.date(millis: predictedStartMills, iso: predictedStartTimestamp)
    }

    var predictedDefault: NocturneForecast? { NocturneForecast(jsonString: predictedDefaultJson, start: predictedStart) }
    var predictedIob: NocturneForecast? { NocturneForecast(jsonString: predictedIobJson, start: predictedStart) }
    var predictedZt: NocturneForecast? { NocturneForecast(jsonString: predictedZtJson, start: predictedStart) }
    var predictedCob: NocturneForecast? { NocturneForecast(jsonString: predictedCobJson, start: predictedStart) }
    var predictedUam: NocturneForecast? { NocturneForecast(jsonString: predictedUamJson, start: predictedStart) }
}

/// `GET /api/v4/device-status/pump`.
///
/// Note there is no basal rate here: the snapshot carries reservoir, battery and
/// pump state, and the running basal is on `GET /api/v4/insulin/temp-basals`.
struct PumpSnapshot: Decodable, Sendable, Equatable {
    let id: String?
    let reservoir: Double?
    let batteryPercent: Int?
    let bolusing: Bool?
    let suspended: Bool?
    let pumpStatus: String?
    let clock: String?
    let timestamp: String?
    let mills: Int?

    var date: Date? { NocturneTimestamp.date(millis: mills, iso: timestamp) }
    var clockDate: Date? { NocturneTimestamp.parse(clock) }
}

/// `GET /api/v4/insulin/boluses`.
struct Bolus: Decodable, Sendable, Equatable {
    let id: String?
    let insulin: Double?
    let programmed: Double?
    let delivered: Double?
    let bolusType: String?
    let automatic: Bool?
    let kind: String?
    let duration: Int?
    let timestamp: String?
    let mills: Int?
    let utcOffset: Int?

    var date: Date? { NocturneTimestamp.date(millis: mills, iso: timestamp) }

    /// The amount to chart: `insulin` is the one populated on every record seen;
    /// `delivered`/`programmed` are the fallbacks for records that carry those.
    var deliveredInsulin: Double? {
        delivered ?? insulin ?? programmed
    }
}

/// `GET /api/v4/insulin/temp-basals`.
struct TempBasal: Decodable, Sendable, Equatable {
    let id: String?
    let rate: Double?
    let scheduledRate: Double?
    let percent: Double?
    let rateFromSchedule: Bool?
    /// Numeric enum on the wire (0 for a device-set rate in the observed data).
    let origin: Int?
    let originEvidence: Int?
    let startTimestamp: String?
    let endTimestamp: String?
    let startMills: Int?
    let endMills: Int?
    let utcOffset: Int?

    var startDate: Date? { NocturneTimestamp.date(millis: startMills, iso: startTimestamp) }
    var endDate: Date? { NocturneTimestamp.date(millis: endMills, iso: endTimestamp) }

    var duration: TimeInterval? {
        guard let startDate, let endDate else { return nil }
        return endDate.timeIntervalSince(startDate)
    }
}

/// `GET /api/v4/nutrition/carbs`.
///
/// The path is `/nutrition/carbs`, not `/nutrition` — the bare path is a 404 on
/// the live instance.
struct CarbIntake: Decodable, Sendable, Equatable {
    let id: String?
    let carbs: Double?
    let absorptionTime: Double?
    let timestamp: String?
    let mills: Int?
    let utcOffset: Int?

    var date: Date? { NocturneTimestamp.date(millis: mills, iso: timestamp) }
}

/// Optional capability of a token provider: force a refresh even though the
/// cached access token has not expired yet, for the 401-retry path.
///
/// `NocturneTokenSource` adopts this, so the 401 retry rotates the token instead
/// of re-sending the one the server just rejected. A provider without the
/// capability still gets a retry, but only a refresh that the clock agrees with.
protocol NocturneForcingRefresh: Sendable {
    func refreshedAccessToken() async throws -> String
}
