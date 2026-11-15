//
//  NocturneMapping.swift
//  GlucoseBar
//
//  Turns v4 wire records into the types the rest of the app already speaks:
//  `GlucoseEntry` for the chart, `GlucoseSourceExtraProperties` for the AID
//  panel and forecasts, and the existing Nightscout treatment classes for
//  boluses, temp basals and carbs.
//
//  Everything here is pure: no networking, no logging of values, no assumptions
//  beyond the shapes recorded from the tenant.
//

import Foundation

enum NocturneMapping {

    // MARK: - Glucose

    /// Newest-first, matching what `Glucose` and the chart expect (the API is
    /// queried with `sort=timestamp_desc`).
    static func glucoseEntries(from records: [SensorGlucose]) -> [GlucoseEntry] {
        records.compactMap(glucoseEntry(from:))
    }

    static func glucoseEntry(from record: SensorGlucose) -> GlucoseEntry? {
        guard let glucose = record.glucoseMgdl, let date = record.date else {
            // A record without a value or a timestamp is not a reading; skipping it
            // is better than inventing a zero.
            return nil
        }

        return GlucoseEntry(
            glucose: glucose,
            date: date,
            glucoseType: .sensor,
            trend: glucoseTrend(from: record.parsedTrend),
            // The wire leaves trendRate and delta null today; when a tenant does
            // populate them, trendRate is the better of the two.
            changeRate: record.trendRate ?? record.delta,
            id: record.id
        )
    }

    static func glucoseTrend(from trend: NocturneTrend?) -> GlucoseEntry.GlucoseTrend? {
        switch trend {
        case .doubleUp: return .upUpUp
        case .singleUp: return .upUp
        case .fortyFiveUp: return .up
        case .flat: return .flat
        case .fortyFiveDown: return .down
        case .singleDown: return .downDown
        case .doubleDown: return .downDownDown
        case .notComputable: return .notComputable
        case .rateOutOfRange: return .rateOutOfRange
        case nil: return nil
        }
    }

    // MARK: - AID

    /// The algorithm string the APS snapshot reports ("Trio" on the recorded
    /// tenant). An empty string means no loop at all; anything unrecognized is
    /// `.unknown` rather than silently dropped.
    static func aidDevice(from algorithm: String?) -> GlucoseSourceDevice {
        guard let algorithm = algorithm?.trimmingCharacters(in: .whitespacesAndNewlines),
              !algorithm.isEmpty else {
            return .null
        }

        let normalized = algorithm.lowercased()
        if normalized.contains("trio") { return .trio }
        if normalized.contains("aaps") { return .aaps }
        if normalized.contains("openaps") { return .openaps }
        if normalized.contains("loop") { return .loop }
        if normalized.contains("control") { return .controliq }
        return .unknown
    }

    /// Builds the AID extras from the latest snapshots.
    ///
    /// A user with no loop (`aps == nil`) gets the empty properties — aid `.null`,
    /// no forecasts, no reason — so the UI shows glucose only and raises no AID
    /// issue.
    static func extras(
        aps: ApsSnapshot?,
        pump: PumpSnapshot?,
        latestTempBasal: TempBasal?
    ) -> GlucoseSourceExtraProperties {
        var extras = GlucoseSourceExtraProperties()

        guard let aps else { return extras }

        let aid = aidDevice(from: aps.aidAlgorithm)
        extras.aid = aid
        extras.iob = aps.iob
        extras.cob = aps.cob
        extras.eventualGlucose = aps.eventualBg.map(Double.init)
        extras.glucoseTarget = aps.targetBg.map(Double.init)

        // The running basal is on the temp-basal record; the APS snapshot carries
        // the rate the loop enacted, which is the fallback.
        extras.basalRate = latestTempBasal?.rate ?? aps.enactedRate

        // The forecast origin is also the last time the loop ran, and the chart
        // steps every curve from it in five-minute increments.
        extras.enactedAt = aps.predictedStart ?? latestTempBasal?.startDate

        // The wire's full reason text lives inside `enactedJson`, which the model
        // does not carry; the short status string is what the app's other provider
        // shows. A suspended pump is the one pump fact that changes it.
        if pump?.suspended == true {
            extras.reason = String(localized: "Pump suspended", comment: "Loop status text shown when the pump reports suspended")
        } else if aid != .null {
            extras.reason = "\(aid.presentable) active"
        }

        // `predictedDefault` is Trio's primary curve and has no slot of its own in
        // AIDForecasts; it stands in for IOB when the IOB curve is absent.
        extras.forecasts = AIDForecasts(
            iob: aps.predictedIob?.values ?? aps.predictedDefault?.values,
            cob: aps.predictedCob?.values,
            zt: aps.predictedZt?.values,
            uam: aps.predictedUam?.values
        )

        return extras
    }

    // MARK: - Treatments

    /// The treatments from one fetch, in Nocturne's own shapes.
    ///
    /// The Nightscout treatment classes under `GlucoseBar/Nightscout/Treatments/`
    /// are **not part of the app target** — they are orphaned on disk and absent
    /// from `project.pbxproj` — so there is nothing to convert into without a
    /// project-file change, which is outside this unit's paths. The decoded v4
    /// records are kept instead, and this struct is what the provider hands on.
    struct Treatments: Sendable {
        var boluses: [Bolus] = []
        var tempBasals: [TempBasal] = []
        var carbs: [CarbIntake] = []

        var isEmpty: Bool { boluses.isEmpty && tempBasals.isEmpty && carbs.isEmpty }
    }
}
