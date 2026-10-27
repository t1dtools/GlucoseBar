//
//  KeychainCredentialStore.swift
//  GlucoseBar
//

import Foundation
import OSLog
import Security

/// Keychain-backed storage for provider credentials.
///
/// Items are generic passwords with `service` set to the bundle identifier and
/// `account` set to `"<sourceUUID>.<field>"`, mirroring the namespaced
/// `UserDefaults` keys they replace.
///
/// Four details are load-bearing, and the first two exist because getting them
/// wrong lost a user's credentials:
///
/// * **Reads search both stores.** `kSecUseDataProtectionKeychain` selects the
///   modern store; the legacy login keychain is what an ad-hoc or unsigned build
///   falls back to. Which store holds an item depends on which build wrote it, so
///   reading only the "current" one makes credentials silently unreachable.
/// * **Writes are verified by reading back**, and only then is any other copy
///   removed. A write that reports success but does not persist must never be
///   treated as durable.
/// * **Reads ask for both classes** (`kSecAttrSynchronizableAny`), because an item
///   written as synchronizable is not returned by a query that asks only for
///   non-synchronizable items.
/// * **The cross-class cleanup only runs on the modern store**, the only one where
///   the two classes are genuinely distinct. The legacy keychain is a single item
///   space and ignores the flag when matching, so a delete carrying
///   `kSecAttrSynchronizable: true` there matches an item written as
///   non-synchronizable — it deleted the item that had just been stored.
struct KeychainCredentialStore: CredentialStoring {

    /// The two stores a credential can live in.
    enum Backend: CaseIterable {
        case dataProtection
        case legacy

        var queryValue: Bool { self == .dataProtection }
        var name: String { self == .dataProtection ? "modern" : "login" }
    }

    /// Overridable so the integration test can use a scratch service name instead
    /// of touching the app's real items.
    let service: String

    init(service: String = "t1d.tools.GlucoseBar") {
        self.service = service
    }

    private var logger: Logger {
        Logger(subsystem: "tools.t1d.GlucoseBar", category: "credentials")
    }

    /// The store to write to, and to try first when reading.
    ///
    /// The modern store is preferred because it is what makes `kSecAttrAccessible`
    /// meaningful on macOS. Ad-hoc and unsigned builds cannot use it
    /// (`errSecMissingEntitlement`, -34018) and learn that from the first failed
    /// operation rather than from a probe: a probe reads an item that does not
    /// exist, gets `errSecItemNotFound`, and never sees the entitlement error.
    private var preferredBackend: Backend {
        BackendState.shared.dataProtectionUsable ? .dataProtection : .legacy
    }

    private var readOrder: [Backend] {
        preferredBackend == .dataProtection ? [.dataProtection, .legacy] : [.legacy, .dataProtection]
    }

    // MARK: - CredentialStoring

    func secret(for field: CredentialField, sourceId: UUID) throws -> String? {
        var lastError: Error?

        for backend in readOrder {
            do {
                if let value = try read(field, sourceId: sourceId, backend: backend) {
                    // Found in the store this build does not normally use — move it
                    // forward so the next launch reads it directly.
                    if backend != preferredBackend {
                        logger.dlog("\(field.rawValue) was in the \(backend.name) keychain; moving it to the \(preferredBackend.name) one", category: "credentials", level: .default)
                        do {
                            try write(value, for: field, sourceId: sourceId, mode: CredentialSyncPreference.mode)
                        } catch {
                            // The value is still readable where it is, so do not fail.
                            logger.dlog("Could not move \(field.rawValue) to the \(preferredBackend.name) keychain: \(error)", category: "credentials", level: .error)
                        }
                    }
                    return value
                }
            } catch {
                lastError = error
            }
        }

        if let lastError { throw lastError }
        return nil
    }

    func setSecret(_ secret: String, for field: CredentialField, sourceId: UUID) throws {
        try write(secret, for: field, sourceId: sourceId, mode: CredentialSyncPreference.mode)
    }

    func deleteSecret(for field: CredentialField, sourceId: UUID) throws {
        var lastError: Error?
        for backend in usableBackends {
            for synchronizable in [false, true] {
                do {
                    try delete(field, sourceId: sourceId, backend: backend, synchronizable: synchronizable)
                } catch {
                    lastError = error
                }
            }
        }
        if let lastError { throw lastError }
    }

    func deleteAll(for sourceId: UUID) throws {
        for field in CredentialField.allCases {
            try deleteSecret(for: field, sourceId: sourceId)
        }
    }

    func deleteAllSecrets() throws {
        var lastError: Error?
        for backend in usableBackends {
            for synchronizable in [false, true] {
                let query: [CFString: Any] = [
                    kSecClass: kSecClassGenericPassword,
                    kSecAttrService: service,
                    kSecAttrSynchronizable: synchronizable,
                    kSecUseDataProtectionKeychain: backend.queryValue,
                ]
                let status = SecItemDelete(query as CFDictionary)

                if status == errSecMissingEntitlement, backend == .dataProtection {
                    BackendState.shared.fallBackToLegacyKeychain(logger: logger)
                    continue
                }
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    lastError = CredentialStoreError.keychain(status: status)
                    continue
                }
            }
        }
        if let lastError { throw lastError }
    }

    func migrateSecrets(for sourceId: UUID, to mode: CredentialSyncMode) throws {
        for field in CredentialField.allCases {
            // Reads accept either store, so this also picks up a copy written before
            // the toggle was flipped, or by a differently signed build.
            guard let existing = try secret(for: field, sourceId: sourceId) else { continue }
            try write(existing, for: field, sourceId: sourceId, mode: mode)
        }
    }

    /// Presence only — which store holds each field, never a value.
    ///
    /// Reports the store that has it, "absent" when neither does, and the `OSStatus`
    /// when a store could not be queried at all. An unreadable store and an empty
    /// one are different problems, and reporting both as "absent" sent someone
    /// hunting for credentials that were there the whole time.
    func presenceDescription(for sourceId: UUID) -> String {
        CredentialField.allCases.map { field in
            let parts = Backend.allCases.compactMap { backend -> String? in
                switch readResult(field, sourceId: sourceId, backend: backend) {
                case .found: return backend.name
                case .absent: return nil
                case .unreadable(let status): return "\(backend.name)=unreadable(\(status))"
                }
            }
            return "\(field.rawValue)=\(parts.isEmpty ? "absent" : parts.joined(separator: "+"))"
        }.joined(separator: " ")
    }

    var activeStoreDescription: String {
        switch preferredBackend {
        case .dataProtection: return "modern keychain"
        case .legacy: return "login keychain (this build cannot use the modern one)"
        }
    }

    // MARK: - Internals

    private func account(_ field: CredentialField, _ sourceId: UUID) -> String {
        "\(sourceId.uuidString).\(field.rawValue)"
    }

    private func baseQuery(
        _ field: CredentialField,
        _ sourceId: UUID,
        synchronizable: Any,
        backend: Backend
    ) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account(field, sourceId),
            kSecAttrSynchronizable: synchronizable,
            kSecUseDataProtectionKeychain: backend.queryValue,
        ]
    }

    /// Reads from one specific store. A store that is unusable throws, and the
    /// caller's read loop moves on to the other one.
    private enum ReadResult {
        case found
        case absent
        case unreadable(Int32)
    }

    private func readResult(_ field: CredentialField, sourceId: UUID, backend: Backend) -> ReadResult {
        do {
            return try read(field, sourceId: sourceId, backend: backend) == nil ? .absent : .found
        } catch CredentialStoreError.keychain(let status) {
            return .unreadable(status)
        } catch {
            return .unreadable(0)
        }
    }

    private func read(_ field: CredentialField, sourceId: UUID, backend: Backend) throws -> String? {
        var query = baseQuery(field, sourceId, synchronizable: kSecAttrSynchronizableAny, backend: backend)
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let secret = String(data: data, encoding: .utf8) else {
                throw CredentialStoreError.keychain(status: status)
            }
            return secret
        case errSecItemNotFound:
            return nil
        default:
            throw CredentialStoreError.keychain(status: status)
        }
    }

    /// Adds or updates the item in the preferred store, learning the -34018
    /// fallback if the modern store is unavailable, then **verifies it is readable**
    /// before removing any copy in the other store.
    ///
    /// The verification is the important part: without it, a write that reported
    /// success but did not persist would take the caller's fallback copy with it.
    private func write(_ secret: String, for field: CredentialField, sourceId: UUID, mode: CredentialSyncMode) throws {
        let backend = try addOrUpdate(secret, for: field, sourceId: sourceId, mode: mode)

        guard try read(field, sourceId: sourceId, backend: backend) == secret else {
            logger.dlog("Wrote \(field.rawValue) to the \(backend.name) keychain but could not read it back", category: "credentials", level: .error)
            throw CredentialStoreError.verificationFailed
        }

        // Only the modern store really separates the two classes; on the legacy one
        // this delete would match, and remove, the item just written.
        guard backend == .dataProtection else { return }

        do {
            try delete(field, sourceId: sourceId, backend: backend, synchronizable: !mode.isSynchronizable)

            // The tidy-up must not have taken our item with it. If it did, put it
            // back rather than leaving the user without a credential.
            if try read(field, sourceId: sourceId, backend: backend) != secret {
                logger.dlog("Tidying the other class removed the live \(field.rawValue); re-adding it", category: "credentials", level: .error)
                _ = try addOrUpdate(secret, for: field, sourceId: sourceId, mode: mode)
            }
        } catch {
            logger.dlog("Could not tidy the other class for \(field.rawValue): \(error)", category: "credentials", level: .error)
        }
    }

    /// Add-or-update with no cleanup, returning the store it succeeded on.
    @discardableResult
    private func addOrUpdate(_ secret: String, for field: CredentialField, sourceId: UUID, mode: CredentialSyncMode) throws -> Backend {
        let data = Data(secret.utf8)

        func attempt(_ backend: Backend) -> OSStatus {
            let updateQuery = baseQuery(field, sourceId, synchronizable: mode.isSynchronizable, backend: backend)
            let attributes: [CFString: Any] = [
                kSecValueData: data,
                kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
            ]

            let updateStatus = SecItemUpdate(updateQuery as CFDictionary, attributes as CFDictionary)
            guard updateStatus == errSecItemNotFound else { return updateStatus }

            var addQuery = updateQuery
            addQuery[kSecValueData] = data
            addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(addQuery as CFDictionary, nil)
        }

        let preferred = preferredBackend
        var status = attempt(preferred)
        var used = preferred

        if status == errSecMissingEntitlement, preferred == .dataProtection {
            BackendState.shared.fallBackToLegacyKeychain(logger: logger)
            used = .legacy
            status = attempt(.legacy)
        }

        guard status == errSecSuccess else {
            throw CredentialStoreError.keychain(status: status)
        }
        return used
    }

    /// The stores worth touching: the modern one is skipped once we know this build
    /// cannot use it, so a delete does not fail on an entitlement it will never have.
    private var usableBackends: [Backend] {
        Backend.allCases.filter { $0 == .legacy || BackendState.shared.dataProtectionUsable }
    }

    private func delete(_ field: CredentialField, sourceId: UUID, backend: Backend, synchronizable: Bool) throws {
        let query = baseQuery(field, sourceId, synchronizable: synchronizable, backend: backend)
        let status = SecItemDelete(query as CFDictionary)

        // An unusable modern store holds nothing; that is not a failure.
        if status == errSecMissingEntitlement, backend == .dataProtection {
            BackendState.shared.fallBackToLegacyKeychain(logger: logger)
            return
        }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status: status)
        }
    }
}

/// Remembers whether this process can use the data-protection keychain, so the
/// -34018 fallback is learned once rather than re-tried on every operation.
private final class BackendState: @unchecked Sendable {
    static let shared = BackendState()

    private let lock = NSLock()
    private var usable = true

    var dataProtectionUsable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return usable
    }

    func fallBackToLegacyKeychain(logger: Logger) {
        lock.lock()
        let wasUsable = usable
        usable = false
        lock.unlock()

        guard wasUsable else { return }
        logger.dlog("Data protection keychain unavailable in this build; using the legacy keychain", category: "credentials", level: .default)
    }
}
