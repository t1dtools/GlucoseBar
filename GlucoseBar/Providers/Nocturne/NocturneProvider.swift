//
//  NocturneProvider.swift
//  GlucoseBar
//
//  The app's Nocturne provider: fetch the readings, map them into GlucoseBar's
//  own types, and report issues the way the other providers do.
//
//  Shape follows Nightscout: a full window on a cold start and at least every 15
//  minutes, a single-reading top-up in between, and an AID panel fed only when the
//  user has enabled it *and* the tenant has an APS snapshot to offer. A tenant
//  with no loop produces glucose only and no issue.
//

import Foundation
import OSLog

final class Nocturne: Provider, @unchecked Sendable {

    /// Tenant root, as typed in Settings.
    let baseURL: String
    /// Supplies a valid bearer token, refreshing the stored grant when needed.
    let tokenProvider: any NocturneTokenProvider & Sendable
    /// Whether the AID panel (APS/pump snapshots, treatments) is fetched.
    let aidEnabled: Bool
    /// HTTP transport, injectable so the fetch cycle can be driven against
    /// scripted responses.
    private let transport: any NocturneHTTPTransport

    /// 288 five-minute readings is the same 24-hour window Nightscout keeps.
    private static let fullFetchLimit = 288
    /// A full refetch at least this often keeps the window honest without asking
    /// the tenant for 288 rows on every cycle.
    private static let fullFetchInterval: TimeInterval = 900
    private static let incrementalFetchLimit = 1
    /// After this long without a fetch, take the full window again — the app may
    /// have been asleep and the single-reading top-up would leave a gap.
    private static let staleFetchInterval: TimeInterval = 400
    /// Treatments only feed the AID panel and the loop's recent history; six hours
    /// covers every chart window the app offers.
    private static let treatmentWindow: TimeInterval = 6 * 60 * 60
    private static let treatmentLimit = 100

    private var lastFullFetch: Date = .distantPast
    private var isFetchingReadings = false

    /// The treatments from the last successful fetch. Held here for the chart; no
    /// view reads them yet.
    private(set) var latestTreatments = NocturneMapping.Treatments()

    init(
        baseURL: String,
        tokenProvider: any NocturneTokenProvider & Sendable,
        aidEnabled: Bool,
        transport: any NocturneHTTPTransport = NocturneURLSessionTransport()
    ) {
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.aidEnabled = aidEnabled
        self.transport = transport
        super.init()
        self.isBaseProvider = false
        self.type = .nocturne
    }

    // MARK: - Fetch

    @MainActor
    override internal func fetch() async {
        plog("nocturne.fetch", category: "nocturne", level: .debug)

        guard let client = apiClient() else {
            setIssue(
                String(localized: "Nocturne is not set up. Enter your tenant address in Settings.", comment: "Error when the Nocturne tenant address is missing or unusable"),
                kind: .configuration
            )
            return
        }

        if isFetchingReadings {
            plog("nocturne.fetch already in progress", category: "nocturne", level: .debug)
            return
        }
        isFetchingReadings = true
        defer { isFetchingReadings = false }

        let limit = readingsLimit()
        lastFetch = Date()

        do {
            let page = try await client.sensorGlucose(limit: limit)
            guard !Task.isCancelled else { return }
            noteResponseReceived()
            // The AID stage below can raise an issue of its own, and clearing here
            // made the banner flip cleared→set on every cycle for a loop-bearing
            // tenant. The board is cleared by whichever stage ran: glucose alone,
            // or the AID stage when it has nothing to report.
            if !aidEnabled {
                clearIssue()
            }

            let entries = NocturneMapping.glucoseEntries(from: page.data)
            if limit == Self.incrementalFetchLimit {
                merge(entries)
            } else {
                setGlucoseEntries(entries)
                lastFullFetch = Date()
            }

            plog("nocturne.fetch: \(entries.count) readings (limit \(limit)), \(getSafeGlucoseEntries().count) cached",
                 category: "nocturne", level: .debug)

            if aidEnabled {
                await loadAIDExtras(client: client)
            }
        } catch let error as NocturneAPIError {
            report(error)
        } catch {
            noteTransportFailure()
            setIssue(
                String(localized: "Could not read from Nocturne. Check the address and your connection.", comment: "Error when a Nocturne fetch fails below HTTP"),
                kind: .transient
            )
        }
    }

    /// A user with no loop gets the empty extras and no issue: there is nothing to
    /// report, because there is no AID system to report about.
    @MainActor
    private func loadAIDExtras(client: NocturneAPIClient) async {
        do {
            let apsPage = try await client.apsSnapshots(limit: 1)
            guard !Task.isCancelled else { return }
            noteResponseReceived()

            guard let aps = apsPage.data.first else {
                GlucoseSourceExtras = NocturneMapping.extras(aps: nil, pump: nil, latestTempBasal: nil)
                RemoteGlucoseSource = .null
                // No loop to report about: a healthy fetch clears the board.
                clearIssue()
                return
            }

            let pumpPage = try await client.pumpSnapshots(limit: 1)
            guard !Task.isCancelled else { return }
            noteResponseReceived()

            let from = Date().addingTimeInterval(-Self.treatmentWindow)
            let tempBasalPage = try await client.tempBasals(from: from, limit: Self.treatmentLimit)
            guard !Task.isCancelled else { return }
            noteResponseReceived()

            let bolusPage = try await client.boluses(from: from, limit: Self.treatmentLimit)
            guard !Task.isCancelled else { return }
            noteResponseReceived()

            let carbPage = try await client.carbIntakes(from: from, limit: Self.treatmentLimit)
            guard !Task.isCancelled else { return }
            noteResponseReceived()

            let device = NocturneMapping.aidDevice(from: aps.aidAlgorithm)
            if device != .null {
                RemoteGlucoseSource = device
            }

            // A temp basal that has already ended is not the running rate: without
            // the end filter the newest one in the six-hour window would show as
            // current for hours after it stopped. The APS snapshot's enacted rate
            // is the fallback in `extras`.
            let now = Date()
            let latestTempBasal = tempBasalPage.data
                .filter { $0.rate != nil && ($0.endDate ?? .distantPast) > now }
                .max { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }

            GlucoseSourceExtras = NocturneMapping.extras(aps: aps, pump: pumpPage.data.first, latestTempBasal: latestTempBasal)
            latestTreatments = NocturneMapping.Treatments(
                boluses: bolusPage.data,
                tempBasals: tempBasalPage.data,
                carbs: carbPage.data
            )

            plog("nocturne: AID \(device.rawValue), \(bolusPage.data.count) boluses, \(tempBasalPage.data.count) temp basals, \(carbPage.data.count) carbs",
                 category: "nocturne", level: .debug)
            // Both stages are healthy: the AID stage owns the clear so it does not
            // happen before this stage has had its say.
            clearIssue()
        } catch let error as NocturneAPIError {
            // The glucose fetch already succeeded, so this is about the AID
            // endpoints, not the tenant address. Keep the readings.
            reportAIDFailure(error)
        } catch {
            noteTransportFailure()
        }
    }

    // MARK: - Credentials

    override internal func verifyCredentials() async -> Bool {
        plog("nocturne.verifyCredentials", category: "nocturne", level: .debug)

        guard let client = apiClient() else {
            setIssue(
                String(localized: "Nocturne is not set up. Enter your tenant address in Settings.", comment: "Error when the Nocturne tenant address is missing or unusable"),
                kind: .configuration
            )
            return false
        }

        // If a fetch is mid-flight the token work is already happening; wait
        // briefly rather than racing it.
        if isAuthenticating {
            for _ in 0..<20 {
                if !isAuthenticating { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }

        isAuthenticating = true
        defer { isAuthenticating = false }

        do {
            // A single reading proves the grant is accepted end to end. No history
            // is fetched, which is the point of a verify-only check.
            _ = try await client.sensorGlucose(limit: 1)
            noteResponseReceived()
            clearIssue()
            return true
        } catch let error as NocturneAPIError {
            report(error)
            return false
        } catch {
            noteTransportFailure()
            setIssue(
                String(localized: "Could not reach Nocturne. Check the address and your connection.", comment: "Error when a Nocturne verification fails below HTTP"),
                kind: .transient
            )
            return false
        }
    }

    // MARK: - Helpers

    /// Builds the client for the configured tenant. `nil` means the address is
    /// unusable, which the caller reports as a configuration problem.
    private func apiClient() -> NocturneAPIClient? {
        guard let tenant = NocturneTenant.url(from: baseURL) else {
            return nil
        }
        return NocturneAPIClient(baseURL: tenant, tokenProvider: tokenProvider, transport: transport)
    }

    private func readingsLimit() -> Int {
        if getSafeGlucoseEntries().isEmpty { return Self.fullFetchLimit }
        if lastFullFetch.timeIntervalSinceNow < -Self.fullFetchInterval { return Self.fullFetchLimit }
        if lastFetch.timeIntervalSinceNow < -Self.staleFetchInterval { return Self.fullFetchLimit }
        return Self.incrementalFetchLimit
    }

    /// Adds the incremental readings to the front of the cache, deduplicated by
    /// id, and keeps the window at 24 hours.
    private func merge(_ incoming: [GlucoseEntry]) {
        let existing = getSafeGlucoseEntries()
        let known = Set(existing.compactMap(\.id))
        let fresh = incoming.filter { entry in
            guard let id = entry.id else { return true }
            return !known.contains(id)
        }
        guard !fresh.isEmpty else { return }

        var updated = existing
        updated.insert(contentsOf: fresh, at: 0)
        if updated.count > Self.fullFetchLimit {
            updated.removeLast(updated.count - Self.fullFetchLimit)
        }
        setGlucoseEntries(updated)
    }

    /// One place that decides what an API failure means for the provider:
    /// transport failures feed the offline indicator, any HTTP response proves the
    /// host is reachable, and the error's own classification drives the UI.
    private func report(_ error: NocturneAPIError) {
        if case .transport = error {
            noteTransportFailure()
        } else {
            noteResponseReceived()
        }
        plog("nocturne request failed: \(error.errorDescription ?? "unknown")", category: "nocturne", level: .error)
        setIssue(error.errorDescription, kind: error.issueKind)
    }

    /// An AID-endpoint failure, reported for what it is.
    ///
    /// Glucose already arrived from this tenant, so the address is demonstrably
    /// right: a 404 here means "this tenant has no APS data at these endpoints",
    /// not "check the tenant address".
    ///
    /// Only a 404 on a tenant that has never reported a loop is silent — there is
    /// no AID system to complain about. A missing scope (403), a server error or a
    /// decoding failure is real even on the very first cycle: `RemoteGlucoseSource`
    /// is only set after a *successful* AID fetch, so gating all failures on it
    /// would leave a broken AID panel unexplained forever.
    private func reportAIDFailure(_ error: NocturneAPIError) {
        if case .transport = error {
            noteTransportFailure()
        } else {
            noteResponseReceived()
        }
        plog("nocturne AID request failed: \(error.errorDescription ?? "unknown")", category: "nocturne", level: .error)

        // A tenant that never had a loop and answers 404: nothing to report, and
        // the healthy glucose fetch clears whatever an earlier cycle left.
        if case .notFound = error, RemoteGlucoseSource == .null {
            clearIssue()
            return
        }

        switch error {
        case .notFound:
            setIssue(
                String(localized: "Nocturne did not return AID data for this tenant. Glucose readings are unaffected.", comment: "Error when a Nocturne AID endpoint answers 404 while glucose still works"),
                kind: .transient
            )
        case .forbidden:
            // A real grant, missing the AID scope: the user can fix that.
            setIssue(error.errorDescription, kind: .credentials)
        default:
            setIssue(error.errorDescription, kind: error.issueKind)
        }
    }
}
