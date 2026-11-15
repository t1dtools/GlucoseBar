//
//  Settings.swift
//  GlucoseBar
//
//  Created by Andreas Stokholm on 2023-09-25.
//

import Foundation
import OSLog

@MainActor
class SettingsStore: ObservableObject, @unchecked Sendable {

    private let settingsQueue = DispatchQueue(label: "tools.t1d.GlucoseBar.settings", attributes: .concurrent)

    /// The defaults store this source reads and writes. Injected so that tests
    /// can run against a scratch suite instead of the user's real settings.
    private let defaults: UserDefaults

    /// Where provider credentials live. Injected so tests (and this app's own
    /// previews) never touch the real keychain.
    private let credentials: CredentialStoring

    // MARK: - Source identity

    /// The UUID that namespaces all UserDefaults keys for this source.
    let sourceId: UUID

    @Published var sourceName: String = "My CGM"
    @Published var iconSymbol: String = "person.fill"
    @Published var iconColor: CodableColor = .white
    @Published var showSourceIcon: Bool = false

    // MARK: - CGM settings

    @Published var glucoseUnit: GlucoseUnit = .mgdl
    @Published var highThreshold: Double = 180
    @Published var lowThreshold: Double = 70
    @Published var glucoseTarget: Double = 100

    @Published var cgmProvider: CGMProvider = .null
    @Published var graphMinutes: Int = 180

    // Nightscout
    @Published var nsURL: String = "https://my.nightscout.site"
    @Published var nsSecret: String = "my-secret"

    // Dexcom Share
    @Published var dxServer: DexcomServer = .ous
    @Published var dxEmail: String = "your@email.com"
    @Published var dxPassword: String = ""

    // Libre LinkUp
    @Published var libreServer: String = ""
    @Published var libreUsername: String = "your@email.com"
    @Published var librePassword: String = ""
    @Published var libreConnectionID: String = ""

    // Tandem Source
    @Published var tandemEmail: String = "your@email.com"
    @Published var tandemPassword: String = ""
    @Published var tandemVerified: Bool = false
    @Published var tandemRegion: TandemRegion = .us
    @Published var tandemPumpAssignmentId: String = ""

    // Nocturne
    /// The tenant's own root address. There is no token field: Nocturne's
    /// credentials are an OAuth record in the keychain, written by the sign-in
    /// flow and never shown.
    @Published var nocturneURL: String = ""
    /// Mirrors the presence of a stored Nocturne record so the settings view can
    /// switch between "Sign in" and "Sign out" without reading the keychain on
    /// every redraw.
    @Published private(set) var nocturneSignedIn: Bool = false
    /// Listens for a grant the OAuth client confirmed dead, so the screen stops
    /// claiming the user is signed in without requiring a restart.
    private var nocturneSessionObserver: NSObjectProtocol?

    // AID
    @Published var aidEnableAID: Bool = false

    @Published var showTimeSince: Bool = false
    @Published var showDelta: Bool = true

    // MenuBar layout options
    @Published var showMenuBarIcon: Bool = false
    @Published var menuBarItems: [MenuBarItemContainer] = []
    @Published var menuBarItemSpacing: CGFloat = 8.0
    @Published var zenMode: Bool = false

    // Chart settings
    @Published var glucoseColorScheme: GlucoseColorScheme = .dynamicColor
    @Published var showHighThreshold: Bool = true
    @Published var showLowThreshold: Bool = true
    @Published var showTarget: Bool = true

    // Trio / AID Specifics
    @Published var aidEnableIntegration: Bool = false

    @Published var trioBarShowIOB: Bool = false
    @Published var trioBarShowCOB: Bool = false
    @Published var trioBarShowEventualGlucose: Bool = false

    @Published var aidChartShowForecast: Bool = true
    @Published var aidChartForecastDisplay: ForecastDisplay = .lines
    @Published var aidChartShowIOB: Bool = true
    @Published var aidChartShowCOB: Bool = true
    @Published var aidChartShowEventualGlucose: Bool = true
    @Published var aidChartShowLoopStatus: Bool = true
    @Published var aidChartShowBasalRate: Bool = true
    @Published var aidChartShowBasalOverlay: Bool = true
    @Published var aidShowBolusHistory: Bool = true
    @Published var aidChartShowModeTimeline: Bool = true
    @Published var aidChartShowActiveInsulin: Bool = true
    @Published var aidChartShowCOBChart: Bool = true

    @Published var validSettings: Bool = false

    /// Set when a credential could not be written to the keychain, so the settings
    /// UI can say so instead of silently dropping what the user typed.
    @Published var credentialSaveError: String?

    /// Fields whose last keychain read failed. A failed read leaves the in-memory
    /// value empty, and empty must never be allowed to delete a stored credential.
    private var credentialFieldsWithFailedReads: Set<CredentialField> = []
    @Published var debugMode: Bool = false

    /// Debug-only VCR proxy base (empty = production URLs). Stored under a
    /// global UserDefaults key, like `debugMode` — one field shared by all
    /// sources, never exposed outside debug mode.
    @Published var vcrProxyAddress: String = ""

    let logger = Logger(subsystem: "tools.t1d.GlucoseBar", category: "settingsstore")

    // MARK: - Init

    /// Designated initialiser. All UserDefaults keys are namespaced to `sourceId`
    /// so that multiple sources never collide.
    public init(sourceId: UUID, defaults: UserDefaults = .standard, credentials: CredentialStoring = KeychainCredentialStore()) {
        self.sourceId = sourceId
        self.defaults = defaults
        self.credentials = credentials
        load()

        nocturneSessionObserver = NotificationCenter.default.addObserver(
            forName: .nocturneSessionEnded,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Pull out the tenant before hopping actors: `Notification` is not
            // Sendable, but the string that names our tenant is.
            let endedTenant = notification.object as? String
            Task { @MainActor [weak self] in
                guard let self, let endedTenant else { return }
                // Only react to our own tenant: the record that died belongs to one.
                guard self.nocturneOAuthClient()?.tenantKey == endedTenant else { return }
                self.refreshNocturneState()
            }
        }
        // Re-open the log file if debug mode was already enabled before this launch.
        // This is where file rotation happens: the previous session's debug.log gets
        // archived with a timestamp before a fresh one is opened.
        if debugMode {
            DebugLogger.shared.enable()
        }
    }

    /// Toggles debug mode and starts/stops the file logger accordingly.
    func setDebugMode(_ enabled: Bool) {
        debugMode = enabled
        defaults.set(enabled, forKey: "debugMode")
        if enabled {
            DebugLogger.shared.enable()
        } else {
            DebugLogger.shared.disable()
        }
    }

    /// Convenience initialiser that generates a fresh UUID.
    /// Use for previews, one-off tests, and the throwaway instance inside
    /// `Glucose.init` (which is immediately replaced by `setSettings`).
    ///
    /// Uses the in-memory credential store on purpose: previews and the throwaway
    /// instance must not touch the user's real keychain.
    public convenience init() {
        self.init(sourceId: UUID(), credentials: InMemoryCredentialStore())
    }

    // MARK: - Key namespacing

    /// Returns a UserDefaults key namespaced to this source's UUID.
    private func key(_ base: String) -> String {
        "\(sourceId.uuidString).\(base)"
    }

    // MARK: - Credentials

    /// Reads a credential, migrating a plaintext copy written by an earlier release
    /// into the keychain the first time it is needed.
    ///
    /// The plaintext copy is only removed once the keychain write has succeeded, so
    /// a failure (a locked keychain, say) leaves the credential working from its old
    /// location rather than losing it. Idempotent: once the item exists it is
    /// returned directly and the legacy key is never consulted again.
    /// Reads a credential, keeping a plaintext copy alongside the keychain one.
    ///
    /// The keychain is the primary store, but the `UserDefaults` copy is
    /// deliberately **kept** rather than deleted after migration. Deleting it meant
    /// an unverified keychain write could leave nothing behind at all — which is how
    /// a credential was lost. Both copies are kept in sync on every save, so a
    /// keychain failure degrades to "the same credential, from the fallback" rather
    /// than to "no credential".
    ///
    /// Trade-off, taken deliberately: credentials stay in plaintext for this
    /// release. A later release can drop the fallback once the keychain path has
    /// been proven in the field.
    private func loadCredential(_ field: CredentialField) -> String {
        let legacyKey = key(field.rawValue)
        let storedFallback = defaults.string(forKey: legacyKey) ?? ""

        do {
            if let stored = try credentials.secret(for: field, sourceId: sourceId), !stored.isEmpty {
                // Keep the fallback in step with the keychain, so a later keychain
                // failure cannot resurrect an older value.
                if stored != storedFallback {
                    defaults.set(stored, forKey: legacyKey)
                }
                return stored
            }
        } catch {
            // A failed read is not the same as "no credential": remember it, because
            // a later save would otherwise see an empty field and delete the stored
            // copy.
            credentialFieldsWithFailedReads.insert(field)
            logger.dlog("Could not read \(field.label) from the keychain: \(error)", category: "settingsstore", level: .error)
        }

        guard !storedFallback.isEmpty else { return "" }

        // Not in the keychain yet (first launch after the update, or the read
        // failed). Store it, but keep the fallback either way.
        do {
            try credentials.setSecret(storedFallback, for: field, sourceId: sourceId)
            logger.dlog("Stored \(field.label) in the keychain", category: "settingsstore", level: .default)
        } catch {
            credentialFieldsWithFailedReads.insert(field)
            logger.dlog("Could not store \(field.label) in the keychain: \(error)", category: "settingsstore", level: .error)
        }

        return storedFallback
    }

    /// Debug-only: which store holds each credential. Presence only, never values.
    var credentialPresenceDescription: String {
        credentials.presenceDescription(for: sourceId)
    }

    /// Debug-only: which keychain this process is actually using.
    var credentialStoreDescription: String {
        credentials.activeStoreDescription
    }

    /// Writes a credential to the keychain and clears any plaintext copy left by an
    /// older release. Never clears `credentialSaveError`: one field failing must not
    /// be masked by the next one succeeding.
    /// Writes a credential to the keychain **and** keeps the plaintext fallback in
    /// sync (see `loadCredential`), so neither store can be the only copy.
    private func saveCredential(_ field: CredentialField, _ value: String) {
        if value.isEmpty, credentialFieldsWithFailedReads.contains(field) {
            // The field is empty because reading it failed, not because the user
            // cleared it. Deleting here would destroy the stored credential.
            credentialSaveError = String(localized: "Could not read your saved credentials, so they were kept. Unlock your login keychain and try again.", comment: "Shown when the stored credentials could not be read and a save was refused to avoid deleting them")
            logger.dlog("Refusing to delete \(field.label): its last read failed, so an empty value means nothing", category: "settingsstore", level: .error)
            return
        }

        // Keep the fallback in step with the keychain copy.
        if value.isEmpty {
            defaults.removeObject(forKey: key(field.rawValue))
        } else {
            defaults.set(value, forKey: key(field.rawValue))
        }

        do {
            if value.isEmpty {
                try credentials.deleteSecret(for: field, sourceId: sourceId)
            } else {
                try credentials.setSecret(value, for: field, sourceId: sourceId)
            }
            credentialFieldsWithFailedReads.remove(field)
        } catch {
            // The value is still in the fallback, so nothing is lost; say so anyway.
            credentialSaveError = String(localized: "Could not save your credentials to the Keychain. Unlock your login keychain and try again.", comment: "Shown when writing a provider credential to the Keychain fails")
            logger.dlog("Could not save \(field.label) to the keychain: \(error)", category: "settingsstore", level: .error)
        }
    }

    /// Removes a credential from the keychain, plus any plaintext copy.
    private func deleteCredential(_ field: CredentialField) {
        do {
            try credentials.deleteSecret(for: field, sourceId: sourceId)
            defaults.removeObject(forKey: key(field.rawValue))
        } catch {
            logger.dlog("Could not delete \(field.label) from the keychain: \(error)", category: "settingsstore", level: .error)
        }
    }

    // MARK: - Load / Save

    func load() {
        settingsQueue.sync {
            loadInternal()
        }
    }

    private func loadInternal() {
        defaults.register(defaults: [key("aidChartShowModeTimeline"): true])

        self.validSettings = defaults.bool(forKey: key("validSettings"))
        self.debugMode = defaults.bool(forKey: "debugMode")
        self.vcrProxyAddress = defaults.string(forKey: "vcrProxyAddress") ?? ""

        // Identity
        self.sourceName = defaults.string(forKey: key("sourceName")) ?? "My CGM"
        self.iconSymbol = defaults.string(forKey: key("iconSymbol")) ?? "person.fill"
        self.showSourceIcon = defaults.bool(forKey: key("showSourceIcon"))
        if let data = defaults.data(forKey: key("iconColor")),
           let color = try? JSONDecoder().decode(CodableColor.self, from: data) {
            self.iconColor = color
        } else {
            self.iconColor = .white
        }

        // Nightscout
        self.nsURL = defaults.string(forKey: key("nsURL")) ?? "https://my.nightscout.site"
        self.nsSecret = loadCredential(.nightscoutToken)

        // Dexcom Share
        self.dxEmail = defaults.string(forKey: key("dxEmail")) ?? "your@email.com"
        self.dxPassword = loadCredential(.dexcomPassword)
        let dxSrv = defaults.string(forKey: key("dxServer")) ?? DexcomServer.ous.url
        switch dxSrv {
        case DexcomServer.ous.url:
            self.dxServer = .ous
        case DexcomServer.us.url:
            self.dxServer = .us
        default:
            self.dxServer = .ous
        }

        // Libre LinkUp
        self.libreUsername = defaults.string(forKey: key("libreUsername")) ?? "your@email.com"
        self.librePassword = loadCredential(.librePassword)
        self.libreConnectionID = defaults.string(forKey: key("libreConnectionID")) ?? ""
        self.libreServer = defaults.string(forKey: key("libreServer")) ?? ""

        self.highThreshold = defaults.double(forKey: key("highThreshold"))
        if (self.highThreshold == 0.0) {
            self.highThreshold = 180
        }

        self.lowThreshold = defaults.double(forKey: key("lowThreshold"))
        if (self.lowThreshold == 0.0) {
            self.lowThreshold = 70
        }

        self.graphMinutes = defaults.integer(forKey: key("graphMinutes"))
        if (self.graphMinutes == 0) {
            self.graphMinutes = 180
        }

        self.showTimeSince = defaults.bool(forKey: key("showTimeSince"))
        self.showDelta = defaults.bool(forKey: key("showDelta"))
        self.showMenuBarIcon = defaults.bool(forKey: key("showMenuBarIcon"))

        let jsonMenuBarItems = defaults.string(forKey: key("menuBarItems"))
        if let jsonMenuBarItems = jsonMenuBarItems {
            let decoder = JSONDecoder()
            if let data = jsonMenuBarItems.data(using: .utf8) {
                do {
                    let decoded = try decoder.decode([MenuBarItemContainer].self, from: data)
                    self.menuBarItems = decoded
                } catch {
                    logger.dlog("Unable to decode menuBarItems object from json saved in UserDefaults: \(String(describing: error))", category: "settingsstore", level: .error)
                    self.menuBarItems = []
                }
            }
        }

        var storedMenuBarItemSpacing = defaults.float(forKey: key("menuBarItemSpacing"))
        if storedMenuBarItemSpacing == 0.0 {
            storedMenuBarItemSpacing = 8.0
        }
        self.menuBarItemSpacing = CGFloat(storedMenuBarItemSpacing)

        self.zenMode = defaults.bool(forKey: key("zenMode"))

        // Legacy values were stored as localized display names, so resolve those
        // too — otherwise changing the app language silently reset the provider.
        // See SettingsIdentifier.
        let cgmProv = defaults.string(forKey: key("cgmProvider")) ?? ""
        if let stored = SettingsIdentifier.resolve(cgmProv, in: CGMProvider.self, sourceName: { $0.presentable }) {
            self.cgmProvider = stored
            self.logger.dlog("cgmProvider was \(stored.rawValue)", category: "settingsstore", level: .default)
        } else {
            self.cgmProvider = .null
            self.logger.dlog("cgmProvider was unset or unrecognised, defaulting to none", category: "settingsstore", level: .default)
        }

        // An absent unit has always meant mmol/L; an unrecognised one means mg/dL.
        if let storedUnit = defaults.string(forKey: key("glucoseUnit")) {
            self.glucoseUnit = SettingsIdentifier.resolve(storedUnit, in: GlucoseUnit.self, sourceName: { $0.presentable }) ?? .mgdl
        } else {
            self.glucoseUnit = .mmoll
        }

        self.glucoseTarget = defaults.double(forKey: key("glucoseTarget"))
        if self.glucoseTarget == 0 {
            self.glucoseTarget = 100.0
        }

        let colorScheme = defaults.string(forKey: key("glucoseColorScheme")) ?? ""
        self.glucoseColorScheme = SettingsIdentifier.resolve(colorScheme, in: GlucoseColorScheme.self, sourceName: { $0.displayName }) ?? .dynamicColor

        self.showHighThreshold = defaults.bool(forKey: key("showHighThreshold"))
        self.showLowThreshold = defaults.bool(forKey: key("showLowThreshold"))
        self.showTarget = defaults.bool(forKey: key("showTarget"))

        self.aidEnableIntegration = defaults.bool(forKey: key("trioEnableIntegration"))

        self.trioBarShowIOB = defaults.bool(forKey: key("trioBarShowIOB"))
        self.trioBarShowCOB = defaults.bool(forKey: key("trioBarShowCOB"))
        self.trioBarShowEventualGlucose = defaults.bool(forKey: key("trioBarShowEventualGlucose"))

        self.aidChartShowForecast = defaults.bool(forKey: key("trioChartShowForecast"))
        let forecastDisplay = defaults.string(forKey: key("trioChartForecastDisplay")) ?? ""
        self.aidChartForecastDisplay = SettingsIdentifier.resolve(forecastDisplay, in: ForecastDisplay.self, sourceName: { $0.presentable }) ?? .lines

        self.aidChartShowIOB = defaults.bool(forKey: key("trioChartShowIOB"))
        self.aidChartShowCOB = defaults.bool(forKey: key("trioChartShowCOB"))
        self.aidChartShowEventualGlucose = defaults.bool(forKey: key("trioChartShowEventualGlucose"))
        self.aidChartShowLoopStatus = defaults.bool(forKey: key("trioChartShowLoopStatus"))
        self.aidChartShowBasalRate = defaults.bool(forKey: key("aidChartShowBasalRate"))
        self.aidChartShowBasalOverlay = defaults.bool(forKey: key("aidChartShowBasalOverlay"))
        self.aidShowBolusHistory = defaults.bool(forKey: key("aidShowBolusHistory"))
        self.aidChartShowModeTimeline = defaults.bool(forKey: key("aidChartShowModeTimeline"))
        self.aidChartShowActiveInsulin = defaults.bool(forKey: key("aidChartShowActiveInsulin"))
        self.aidChartShowCOBChart = defaults.bool(forKey: key("aidChartShowCOBChart"))

        // Tandem Source
        self.tandemEmail = defaults.string(forKey: key("tandemEmail")) ?? "your@email.com"
        self.tandemPassword = loadCredential(.tandemPassword)
        self.tandemVerified = defaults.bool(forKey: key("tandemVerified"))
        let tdmRgn = defaults.string(forKey: key("tandemRegion")) ?? TandemRegion.us.rawValue
        self.tandemRegion = tdmRgn == TandemRegion.eu.rawValue ? .eu : .us
        self.tandemPumpAssignmentId = defaults.string(forKey: key("tandemPumpAssignmentId")) ?? ""

        // Nocturne: address only. The sign-in record lives in the keychain.
        self.nocturneURL = defaults.string(forKey: key("nocturneURL")) ?? ""
        self.refreshNocturneState()

        // AID Source - migrate from legacy aidSource enum if present
        if let oldAidSource = defaults.string(forKey: key("aidSource")) {
            self.aidEnableAID = oldAidSource != "None"
        } else {
            self.aidEnableAID = defaults.bool(forKey: key("aidEnableAID"))
                || (defaults.bool(forKey: key("trioEnableIntegration")) && defaults.string(forKey: key("aidSource")) == nil)
        }
    }

    func save() {
        settingsQueue.async(flags: .barrier) { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                self.saveInternal()
            }
        }
    }

    /// Writes the current state to `defaults`. Called on the main actor by
    /// `save()`; internal rather than private so tests can persist and then
    /// assert without racing the async save queue.
    func saveInternal() {
        credentialSaveError = nil
        defaults.set(true, forKey: key("validSettings"))
        defaults.set(self.debugMode, forKey: "debugMode")
        defaults.set(self.vcrProxyAddress, forKey: "vcrProxyAddress")
        // Persist stable identifiers, never localized display names.
        defaults.set(self.glucoseUnit.rawValue, forKey: key("glucoseUnit"))
        defaults.set(self.cgmProvider.rawValue, forKey: key("cgmProvider"))


        defaults.set(self.showTimeSince, forKey: key("showTimeSince"))
        defaults.set(self.showDelta, forKey: key("showDelta"))
        defaults.set(self.showMenuBarIcon, forKey: key("showMenuBarIcon"))

        do {
            let jsonMenuBarItems = try JSONEncoder().encode(self.menuBarItems)
            if let jsonString = String(data: jsonMenuBarItems, encoding: String.Encoding.utf8) {
                defaults.set(jsonString, forKey: key("menuBarItems"))
            } else {
                logger.dlog("Unable to convert encoded menuBarItems object to string", category: "settingsstore", level: .error)
            }

        } catch {
            logger.dlog("failed to encode menuBarItems object: \(String(describing: error))", category: "settingsstore", level: .error)
        }

        defaults.set(self.menuBarItemSpacing, forKey: key("menuBarItemSpacing"))

        defaults.set(self.zenMode, forKey: key("zenMode"))

        defaults.set(self.graphMinutes, forKey: key("graphMinutes"))

        defaults.set(self.highThreshold, forKey: key("highThreshold"))
        defaults.set(self.lowThreshold, forKey: key("lowThreshold"))

        // Nightscout
        defaults.set(self.nsURL, forKey: key("nsURL"))
        saveCredential(.nightscoutToken, self.nsSecret)

        // Dexcom Share
        defaults.set(self.dxServer.url, forKey: key("dxServer"))
        defaults.set(self.dxEmail, forKey: key("dxEmail"))
        saveCredential(.dexcomPassword, self.dxPassword)

        // Libre LinkUp
        defaults.set(self.libreServer, forKey: key("libreServer"))
        defaults.set(self.libreUsername, forKey: key("libreUsername"))
        saveCredential(.librePassword, self.librePassword)
        defaults.set(self.libreConnectionID, forKey: key("libreConnectionID"))

        defaults.set(self.glucoseTarget, forKey: key("glucoseTarget"))
        defaults.set(self.glucoseColorScheme.rawValue, forKey: key("glucoseColorScheme"))
        defaults.set(self.showHighThreshold, forKey: key("showHighThreshold"))
        defaults.set(self.showLowThreshold, forKey: key("showLowThreshold"))
        defaults.set(self.showTarget, forKey: key("showTarget"))

        defaults.set(self.aidEnableIntegration, forKey: key("trioEnableIntegration"))
        defaults.set(self.trioBarShowIOB, forKey: key("trioBarShowIOB"))
        defaults.set(self.trioBarShowCOB, forKey: key("trioBarShowCOB"))
        defaults.set(self.trioBarShowEventualGlucose, forKey: key("trioBarShowEventualGlucose"))
        defaults.set(self.aidChartShowForecast, forKey: key("trioChartShowForecast"))
        defaults.set(self.aidChartForecastDisplay.rawValue, forKey: key("trioChartForecastDisplay"))
        defaults.set(self.aidChartShowIOB, forKey: key("trioChartShowIOB"))
        defaults.set(self.aidChartShowCOB, forKey: key("trioChartShowCOB"))
        defaults.set(self.aidChartShowEventualGlucose, forKey: key("trioChartShowEventualGlucose"))
        defaults.set(self.aidChartShowLoopStatus, forKey: key("trioChartShowLoopStatus"))
        defaults.set(self.aidChartShowBasalRate, forKey: key("aidChartShowBasalRate"))
        defaults.set(self.aidChartShowBasalOverlay, forKey: key("aidChartShowBasalOverlay"))
        defaults.set(self.aidShowBolusHistory, forKey: key("aidShowBolusHistory"))
        defaults.set(self.aidChartShowModeTimeline, forKey: key("aidChartShowModeTimeline"))
        defaults.set(self.aidChartShowActiveInsulin, forKey: key("aidChartShowActiveInsulin"))
        defaults.set(self.aidChartShowCOBChart, forKey: key("aidChartShowCOBChart"))

        // Tandem Source
        defaults.set(self.tandemEmail, forKey: key("tandemEmail"))
        saveCredential(.tandemPassword, self.tandemPassword)
        defaults.set(self.tandemVerified, forKey: key("tandemVerified"))
        defaults.set(self.tandemRegion.rawValue, forKey: key("tandemRegion"))
        defaults.set(self.tandemPumpAssignmentId, forKey: key("tandemPumpAssignmentId"))

        // Nocturne
        defaults.set(self.nocturneURL, forKey: key("nocturneURL"))

        // AID Source
        defaults.set(self.aidEnableAID, forKey: key("aidEnableAID"))

        // Identity
        defaults.set(self.sourceName, forKey: key("sourceName"))
        defaults.set(self.iconSymbol, forKey: key("iconSymbol"))
        defaults.set(self.showSourceIcon, forKey: key("showSourceIcon"))
        if let data = try? JSONEncoder().encode(self.iconColor) {
            defaults.set(data, forKey: key("iconColor"))
        }

        defaults.synchronize()
        self.loadInternal()
    }

    /// Removes all UserDefaults keys for this source and reloads (returns to
    /// fresh-install defaults). Called by `SourceManager` when the user tries to
    /// delete the last remaining source.
    func resetToDefaults() {
        settingsQueue.async(flags: .barrier) { [weak self] in
            Task { @MainActor in
                self?.resetToDefaultsInternal()
            }
        }
    }

    /// Internal so tests can run it synchronously; the body must remove the
    /// source's keychain credentials as well as its `UserDefaults` keys.
    func resetToDefaultsInternal() {
        let prefix = "\(self.sourceId.uuidString)."
        for k in self.defaults.dictionaryRepresentation().keys where k.hasPrefix(prefix) {
            self.defaults.removeObject(forKey: k)
        }
        // The keychain entries are not part of the settings store, so they
        // have to be removed explicitly — otherwise "reset this source"
        // leaves the credentials behind forever.
        do {
            try self.credentials.deleteAll(for: self.sourceId)
        } catch {
            self.logger.dlog("Could not delete credentials for this source: \(error)", category: "settingsstore", level: .error)
        }
        self.loadInternal()
    }

    /// Deletes the current provider's data.
    ///
    /// Awaiting it guarantees the deletion has been applied, so a caller can
    /// rebuild the running provider afterwards without racing the settings queue.
    /// That matters for Nocturne: its token source caches the access token, so a
    /// provider left running would keep fetching after the user deleted the data.
    func deleteCGMProvider() async {
        await withCheckedContinuation { continuation in
            settingsQueue.async(flags: .barrier) { [weak self] in
                Task { @MainActor in
                    self?.deleteCGMProviderInternal()
                    continuation.resume()
                }
            }
        }
    }

    /// Internal rather than private so tests can run it synchronously instead of
    /// racing the settings queue.
    func deleteCGMProviderInternal() {
        switch self.cgmProvider {
        case .nightscout:
            self.nsURL = ""
            self.nsSecret = ""
            defaults.removeObject(forKey: key("nsURL"))
            deleteCredential(.nightscoutToken)
        case .dexcomshare:
            self.dxServer = .ous
            self.dxEmail = ""
            self.dxPassword = ""
            defaults.removeObject(forKey: key("dxServer"))
            defaults.removeObject(forKey: key("dxEmail"))
            deleteCredential(.dexcomPassword)
        case .tandemsource:
            self.tandemEmail = ""
            self.tandemPassword = ""
            self.tandemVerified = false
            defaults.removeObject(forKey: key("tandemEmail"))
            deleteCredential(.tandemPassword)
            defaults.removeObject(forKey: key("tandemVerified"))
        case .nocturne:
            // Revoke the grant at the tenant, best effort: the local record is
            // worthless to the user either way, and a network call must not block
            // deleting it.
            let storage = nocturneStorage()
            if let client = nocturneOAuthClient(),
               let credentials = try? storage.credentials(forTenant: client.tenantKey) {
                // Cancel any refresh first: it must not write the record back after
                // the delete below.
                client.invalidateSession()
                Task { await client.revoke(credentials) }
            }
            self.nocturneURL = ""
            self.nocturneSignedIn = false
            defaults.removeObject(forKey: key("nocturneURL"))
            deleteCredential(.nocturneCredentials)
            deleteCredential(.nocturneClientId)
        default:
            // noop
            return
        }
    }

    // MARK: - Nocturne

    /// Keychain-backed store for this source's Nocturne record.
    private func nocturneStorage() -> NocturneKeychainCredentials {
        NocturneKeychainCredentials(store: credentials, sourceId: sourceId)
    }

    /// The OAuth client for the configured tenant, or nil when the address is
    /// missing or unusable.
    private func nocturneOAuthClient() -> NocturneOAuthClient? {
        guard let tenant = NocturneTenant.url(from: nocturneURL) else { return nil }
        return NocturneOAuthClient(tenantURL: tenant, storage: nocturneStorage())
    }

    /// The token provider the `Nocturne` provider object is built with.
    ///
    /// `Sendable` is spelled out in the type because the provider is called from
    /// async contexts (the connection test, and a fetch on a background task); a
    /// bare existential would have to cross an actor boundary as non-Sendable.
    func nocturneTokenProvider() -> (any NocturneTokenProvider & Sendable)? {
        guard let client = nocturneOAuthClient() else { return nil }
        return NocturneTokenSource(client: client, storage: nocturneStorage())
    }

    /// The stored grant for the configured tenant, when the user is signed in.
    var nocturneCredentials: NocturneCredentials? {
        guard let client = nocturneOAuthClient(),
              let credentials = try? nocturneStorage().credentials(forTenant: client.tenantKey) else {
            return nil
        }
        return credentials
    }

    private func refreshNocturneState() {
        nocturneSignedIn = nocturneCredentials != nil
    }

    /// Starts a device authorization. The caller shows the code and then calls
    /// `nocturneAwaitApproval`.
    func nocturneSignIn() async throws -> NocturneDeviceAuthorization {
        guard let client = nocturneOAuthClient() else { throw NocturneOAuthError.notConfigured }
        return try await client.startDeviceAuthorization()
    }

    /// Polls until the user approves (or the code expires / is declined) and stores
    /// the resulting credentials.
    @discardableResult
    func nocturneAwaitApproval(_ authorization: NocturneDeviceAuthorization) async throws -> NocturneCredentials {
        guard let client = nocturneOAuthClient() else { throw NocturneOAuthError.notConfigured }
        let credentials = try await client.pollForTokens(authorization)
        refreshNocturneState()
        return credentials
    }

    /// Sign out: revoke at the tenant (best effort) and always clear the record.
    func nocturneSignOut() async {
        let storage = nocturneStorage()
        if let client = nocturneOAuthClient(),
           let credentials = try? storage.credentials(forTenant: client.tenantKey) {
            await client.signOut(credentials)
        } else {
            // No usable client (the address was cleared or edited): drop whatever
            // is stored so the app stops believing it is signed in.
            try? storage.deleteAllCredentials()
        }
        refreshNocturneState()
    }

    /// Cancel a device sign-in that is still polling.
    ///
    /// Cancelling the polling task stops the loop, but a token response already on
    /// its way would still be handed to `pollForTokens`. Bumping the gate's
    /// generation makes that response unusable, so the user is not signed in by
    /// the request they cancelled.
    func nocturneCancelSignIn() {
        nocturneOAuthClient()?.invalidateSession()
    }

    /// Proves the stored grant works end to end: builds the provider and runs its
    /// verify-only check, which fetches a single reading and no history.
    ///
    /// Asking the token source for a token would not be a test at all — a stored
    /// record inside its 60 s margin answers that from the keychain without a
    /// request, so a revoked grant or a dead host would still show "Connection OK".
    private func testNocturneSignIn() async -> ProviderIssueKind {
        guard let tenant = NocturneTenant.url(from: nocturneURL),
              let tokenProvider = nocturneTokenProvider() else {
            return .configuration
        }

        let provider = Nocturne(
            baseURL: tenant.absoluteString,
            tokenProvider: tokenProvider,
            aidEnabled: false
        )
        let verified = await provider.verifyCredentials()
        // A dead grant also means the settings screen must stop saying "Signed in".
        refreshNocturneState()
        if verified { return .none }
        return provider.issueKind == .none ? .transient : provider.issueKind
    }

    /// Runs the provider's credential check and returns the classified issue.
    /// `.none` means the credentials were accepted. Providers set their own
    /// `issueKind` on failure; `.transient` is the safe fallback when one does
    /// not classify.
    func testCGMProvider() async -> ProviderIssueKind {
        if self.cgmProvider == .nocturne {
            // Nocturne has no username or password to hand the provider: proving
            // the sign-in means building the provider and letting it fetch one
            // reading, which exercises the stored grant and the tenant address
            // together. No history is fetched, which is what verify-only is for.
            let kind = await self.testNocturneSignIn()
            self.logger.dlog("testCGMProvider nocturne: \(kind.rawValue)", category: "settingsstore", level: .default)
            return kind
        }

        var provider: Provider
        self.logger.dlog("testCGMProvider: \(self.cgmProvider.presentable)", category: "settingsstore", level: .default)
        switch self.cgmProvider {
        case .simulator:
            provider = Simulator("test auth")
        case .nightscout:
            provider = Nightscout(baseURL: VCRProxy.nightscout() ?? self.nsURL, token: self.nsSecret, aidEnabled: false, verifyOnly: true)
        case .dexcomshare:
            provider = DexcomShare(username: self.dxEmail, password: self.dxPassword, server: self.dxServer, serverURL: VCRProxy.dexcom(account: self.dxEmail))
        case .tandemsource:
            let endpoints = TandemEndpoints(region: self.tandemRegion, vcrBase: VCRProxy.tandem(account: self.tandemEmail))
            provider = TandemSource(email: self.tandemEmail, password: self.tandemPassword, region: self.tandemRegion, endpoints: endpoints)
        default:
            provider = Simulator("")
        }

        self.logger.dlog("testCGMProvider calling verifyCredentials with provider: \(provider.type.presentable)", category: "settingsstore", level: .default)
        let verified = await provider.verifyCredentials()
        if verified { return .none }
        return provider.issueKind == .none ? .transient : provider.issueKind
    }

    func resetApplication() async {
        let installID = defaults.string(forKey: "GlucoseBar.installID")
        if let id = Bundle.main.bundleIdentifier {
            defaults.removePersistentDomain(forName: id)
        }
        // Every source's credentials, not just this one: the whole settings store is
        // being wiped, so the keychain has to follow.
        do {
            try credentials.deleteAllSecrets()
        } catch {
            logger.dlog("Could not delete credentials during a full reset: \(error)", category: "settingsstore", level: .error)
        }
        if let installID {
            defaults.set(installID, forKey: "GlucoseBar.installID")
        }
        defaults.set(true, forKey: "debugMode")
        restartApp()
    }

    // Found at: https://topscrech.medium.com/how-to-programmatically-restart-a-macos-app-in-swift-91cdb02e0ac0
    private func restartApp() {
        let bundlePath = Bundle.main.bundlePath

        let command = """
        sleep 0.1; open "\(bundlePath)"
        """

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = ["-c", command]

        do {
            try task.run()
            exit(0)
        } catch {
            self.logger.dlog("Error restarting app: \(error)", category: "settingsstore", level: .default)
            return
        }
    }

    func disableDebugMode() async -> Bool {
        defaults.set(false, forKey: "debugMode")
        load()
        return true
    }
}

/// Tenant address handling shared by the settings store, the provider
/// construction sites and the liveness probe.
/// Stand-in token provider for a Nocturne source with no usable tenant address.
/// Every call fails with `.notConfigured`, so the provider reports a configuration
/// problem instead of pretending to fetch.
struct UnconfiguredNocturneTokenProvider: NocturneTokenProvider {
    func validAccessToken() async throws -> String {
        throw NocturneOAuthError.notConfigured
    }
}

enum NocturneTenant {
    /// The tenant root for a user-typed address, or nil when it cannot be used.
    /// http(s) only: unlike Nightscout there is no socket on the same string, so a
    /// `ws://` address is a typo here rather than an alternative scheme.
    ///
    /// A path, query or fragment is rejected too: every v4 and OAuth path is
    /// appended to this root, so `https://host/nocturne` would send every request
    /// to `/nocturne/api/…` and 404. The field's copy already says "no path".
    static func url(from raw: String) -> URL? {
        switch ProviderURL.validate(raw) {
        case .success(let url):
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                return nil
            }
            guard isRoot(url) else { return nil }
            return url
        case .failure:
            return nil
        }
    }

    /// Whether a validated address is a bare tenant root: no path beyond `/`, no
    /// query, no fragment. Split out so the settings screen can tell the user why
    /// the address was refused.
    static func isRoot(_ url: URL) -> Bool {
        let path = url.path
        return (path.isEmpty || path == "/") && url.query == nil && url.fragment == nil
    }
}

public enum GlucoseUnit: String, CaseIterable, Identifiable, Sendable {
    case mmoll
    case mgdl
    public var id: String { self.rawValue }
    public var presentable: String {
        switch self {
        case .mmoll:
            return "mmol/L"
        case .mgdl:
            return "mg/dL"
        }
    }
}
