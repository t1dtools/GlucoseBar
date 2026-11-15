//
//  CredentialStore.swift
//  GlucoseBar
//

import Foundation

/// The per-source secrets GlucoseBar stores.
///
/// Raw values match the `UserDefaults` key suffixes used before credentials moved
/// to the Keychain, so migrating an existing installation is a straight read of the
/// old key.
enum CredentialField: String, CaseIterable, Sendable {
    case nightscoutToken = "nsSecret"
    case dexcomPassword = "dxPassword"
    case librePassword = "librePassword"
    case tandemPassword = "tandemPassword"
    /// The whole Nocturne OAuth record (tenant, client id, access token, rotating
    /// refresh token, expiry) as one JSON value. One field on purpose: a refresh
    /// rotates both tokens, and two separate writes could be interrupted between
    /// them, leaving a pair that never authenticates again.
    case nocturneCredentials = "nocturneCredentials"
    /// The anonymous OAuth client registered against the tenant. Kept apart from
    /// the tokens so signing out and back in does not register a second client.
    case nocturneClientId = "nocturneClientId"

    /// Fields that live only in the keychain. They have no legacy `UserDefaults`
    /// counterpart because the values behind them are OAuth tokens, which must
    /// never be mirrored to plaintext the way the password fields were during the
    /// migration: the legacy migration never reaches them and its test skips them.
    var isKeychainOnly: Bool {
        switch self {
        case .nocturneCredentials, .nocturneClientId:
            return true
        case .nightscoutToken, .dexcomPassword, .librePassword, .tandemPassword:
            return false
        }
    }

    /// For diagnostics and error messages only — never the value.
    var label: String {
        switch self {
        case .nightscoutToken:
            return String(localized: "Nightscout token", comment: "Name of a stored credential, used in diagnostics and error messages")
        case .dexcomPassword:
            return String(localized: "Dexcom Share password", comment: "Name of a stored credential, used in diagnostics and error messages")
        case .librePassword:
            return String(localized: "LibreLinkUp password", comment: "Name of a stored credential, used in diagnostics and error messages")
        case .tandemPassword:
            return String(localized: "Tandem Source password", comment: "Name of a stored credential, used in diagnostics and error messages")
        case .nocturneCredentials:
            return String(localized: "Nocturne sign-in", comment: "Name of a stored credential, used in diagnostics and error messages")
        case .nocturneClientId:
            return String(localized: "Nocturne client registration", comment: "Name of a stored credential, used in diagnostics and error messages")
        }
    }
}

enum CredentialStoreError: Error, Equatable {
    /// The keychain returned an unexpected `OSStatus`.
    case keychain(status: Int32)
    /// The write was accepted but the value could not be read back, so it must not
    /// be treated as stored.
    case verificationFailed
    /// The in-memory store, simulating a failed write.
    case unavailable
}

/// Persistence for the secrets that used to sit in plaintext `UserDefaults`.
///
/// A protocol because the app runs against the Keychain while tests run against an
/// in-memory implementation: the unit-test host is ad-hoc signed (where the
/// data-protection keychain is unavailable), and tests must never touch the
/// developer's real keychain.
protocol CredentialStoring: Sendable {
    /// Returns the stored secret, or nil when nothing is stored.
    func secret(for field: CredentialField, sourceId: UUID) throws -> String?
    func setSecret(_ secret: String, for field: CredentialField, sourceId: UUID) throws
    func deleteSecret(for field: CredentialField, sourceId: UUID) throws
    /// Removes every credential belonging to one source.
    func deleteAll(for sourceId: UUID) throws
    /// Removes every credential GlucoseBar stores, for every source. Used by the
    /// "reset all data" path, which wipes the settings store wholesale.
    func deleteAllSecrets() throws
    /// Presence only — which store holds each field, never a value. Lets the debug
    /// screen tell "stored somewhere this build does not look" apart from "not
    /// stored at all".
    func presenceDescription(for sourceId: UUID) -> String

    /// Which store this process is actually reading and writing, for the debug
    /// screen: the choice is made at runtime and is not obvious from the outside.
    var activeStoreDescription: String { get }
}

/// In-memory implementation for tests and previews.
final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {

    private let lock = NSLock()
    private var storage: [String: String] = [:]

    /// When true, every write throws, so a failed write can be tested.
    var failsWrites = false

    /// When true, reads throw — the "keychain is locked" case.
    var failsReads = false

    /// When true, a successful write is not readable back, which is the case that
    /// lost a credential: the write reported success, so the caller deleted its
    /// fallback copy, and the value was not actually there afterwards.
    var hidesWritesFromReads = false

    private var writtenFields: Set<String> = []

    private func key(_ field: CredentialField, _ sourceId: UUID) -> String {
        "\(sourceId.uuidString).\(field.rawValue)"
    }

    func secret(for field: CredentialField, sourceId: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        if failsReads { throw CredentialStoreError.unavailable }
        if hidesWritesFromReads, writtenFields.contains(key(field, sourceId)) { return nil }
        return storage[key(field, sourceId)]
    }

    func setSecret(_ secret: String, for field: CredentialField, sourceId: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        if failsWrites { throw CredentialStoreError.unavailable }
        storage[key(field, sourceId)] = secret
        writtenFields.insert(key(field, sourceId))
    }

    func deleteSecret(for field: CredentialField, sourceId: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key(field, sourceId))
    }

    func deleteAll(for sourceId: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        let prefix = "\(sourceId.uuidString)."
        storage = storage.filter { !$0.key.hasPrefix(prefix) }
    }

    func deleteAllSecrets() throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeAll()
    }

    func presenceDescription(for sourceId: UUID) -> String {
        lock.lock()
        defer { lock.unlock() }
        return CredentialField.allCases.map { field in
            let present = storage[key(field, sourceId)] != nil
            return "\(field.rawValue)=\(present ? "in-memory" : "absent")"
        }.joined(separator: " ")
    }

    var activeStoreDescription: String { "in-memory (tests)" }
}

// MARK: - Nocturne

/// The Nocturne OAuth record exactly as it is stored.
///
/// A local mirror of `NocturneCredentials` so the wire-facing model keeps only
/// `Sendable`/`Equatable` and this file owns the on-disk shape. The two tokens
/// share one JSON value, which is what makes a rotation one keychain write.
struct NocturneCredentialRecord: Codable, Equatable, Sendable {
    var tenantURL: String
    var clientId: String
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date

    init(_ credentials: NocturneCredentials) {
        self.tenantURL = credentials.tenantURL
        self.clientId = credentials.clientId
        self.accessToken = credentials.accessToken
        self.refreshToken = credentials.refreshToken
        self.expiresAt = credentials.expiresAt
    }

    var credentials: NocturneCredentials {
        NocturneCredentials(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            clientId: clientId,
            tenantURL: tenantURL
        )
    }
}

/// The registration half, kept after sign-out so the same client is reused.
struct NocturneClientRecord: Codable, Equatable, Sendable {
    var tenantURL: String
    var clientId: String
}

/// The `NocturneCredentialStoring` the app runs with: this source's Keychain
/// items, through the same `CredentialStoring` every other provider uses.
///
/// Reads are tenant-checked. A record written for one tenant never answers for
/// another, so editing the tenant URL in Settings starts a clean sign-in instead
/// of silently authenticating the old host.
struct NocturneKeychainCredentials: NocturneCredentialStoring {
    private let store: any CredentialStoring
    private let sourceId: UUID

    init(store: any CredentialStoring, sourceId: UUID) {
        self.store = store
        self.sourceId = sourceId
    }

    func registration(forTenant tenantURL: String) throws -> NocturneClientRegistration? {
        guard let record = try decode(NocturneClientRecord.self, field: .nocturneClientId),
              record.tenantURL == tenantURL else { return nil }
        return NocturneClientRegistration(tenantURL: record.tenantURL, clientId: record.clientId)
    }

    func saveRegistration(_ registration: NocturneClientRegistration) throws {
        let record = NocturneClientRecord(tenantURL: registration.tenantURL, clientId: registration.clientId)
        try store.setSecret(try Self.encode(record), for: .nocturneClientId, sourceId: sourceId)
    }

    func credentials(forTenant tenantURL: String) throws -> NocturneCredentials? {
        guard let record = try decode(NocturneCredentialRecord.self, field: .nocturneCredentials),
              record.tenantURL == tenantURL else { return nil }
        return record.credentials
    }

    func saveCredentials(_ credentials: NocturneCredentials) throws {
        let record = NocturneCredentialRecord(credentials)
        try store.setSecret(try Self.encode(record), for: .nocturneCredentials, sourceId: sourceId)
    }

    func deleteCredentials(forTenant tenantURL: String) throws {
        // Tenant-checked like the read above: a sign-out for one tenant must not
        // remove another tenant's record.
        guard let record = try decode(NocturneCredentialRecord.self, field: .nocturneCredentials),
              record.tenantURL == tenantURL else {
            return
        }
        try store.deleteSecret(for: .nocturneCredentials, sourceId: sourceId)
    }

    func deleteAllCredentials() throws {
        try store.deleteSecret(for: .nocturneCredentials, sourceId: sourceId)
    }

    // MARK: - Coding

    /// An unreadable stored value is treated as "no credential" rather than as an
    /// error: a record written by an older build must not wedge sign-in.
    private func decode<T: Decodable>(_ type: T.Type, field: CredentialField) throws -> T? {
        guard let raw = try store.secret(for: field, sourceId: sourceId), !raw.isEmpty else { return nil }
        guard let data = raw.data(using: .utf8) else { return nil }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    private static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        guard let string = String(data: data, encoding: .utf8) else {
            throw CredentialStoreError.verificationFailed
        }
        return string
    }
}
