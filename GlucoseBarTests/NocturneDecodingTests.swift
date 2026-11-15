//
//  NocturneDecodingTests.swift
//  GlucoseBarTests
//

import XCTest
@testable import GlucoseBar

/// Decodes recorded Nocturne v4 payloads from `Fixtures/nocturne` through the
/// models and the mapping.
///
/// The fixtures are trimmed copies of responses recorded from the operator's
/// tenant (the same records the API map cites), with device and app identifiers
/// replaced by placeholders. They are what keeps this suite honest: the
/// assertions below are values that came off the wire, not values the model was
/// written to expect.
final class NocturneDecodingTests: XCTestCase {

    // MARK: - Fixture loading

    private func fixtureData(_ name: String) throws -> Data {
        let bundle = Bundle(for: type(of: self))
        if let url = bundle.url(forResource: name, withExtension: "json", subdirectory: "nocturne") {
            return try Data(contentsOf: url)
        }
        // The directory is a folder reference, so it lands in Resources as
        // `nocturne/`. Fail loudly rather than silently skipping the suite.
        if let resources = bundle.resourceURL {
            let url = resources.appendingPathComponent("nocturne/\(name).json")
            if FileManager.default.fileExists(atPath: url.path) {
                return try Data(contentsOf: url)
            }
        }
        XCTFail("Fixture \(name).json is not in the test bundle")
        return Data()
    }

    private func decode<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try JSONDecoder().decode(type, from: try fixtureData(name))
    }

    // MARK: - Sensor glucose

    func testSensorGlucoseDecodesValuesTimesAndTrend() throws {
        let page = try decode(NocturnePage<SensorGlucose>.self, "sensor-glucose")

        XCTAssertEqual(page.data.count, 3)
        XCTAssertEqual(page.pagination?.limit, 3)
        XCTAssertEqual(page.pagination?.offset, 0)

        let first = try XCTUnwrap(page.data.first)
        XCTAssertEqual(first.mgdl, 210)
        XCTAssertEqual(first.glucoseMgdl, 210)
        XCTAssertEqual(first.direction, "Flat", "the wire sends the Nightscout-cased string")
        XCTAssertEqual(first.trend, "Flat", "trend duplicates direction")
        XCTAssertEqual(first.parsedTrend, .flat)
        XCTAssertNil(first.trendRate)
        XCTAssertNil(first.delta)

        // `mills` is epoch milliseconds and must win over the ISO string.
        XCTAssertEqual(first.mills, 1_794_702_232_223)
        XCTAssertEqual(try XCTUnwrap(first.date).timeIntervalSince1970, 1_794_702_232.223, accuracy: 0.001)

        XCTAssertEqual(page.data.map(\.mgdl), [210, 208, 206])
        XCTAssertTrue(page.data[0].date! > page.data[1].date!, "records are newest first")
    }

    func testSensorGlucoseMapsToGlucoseEntries() throws {
        let page = try decode(NocturnePage<SensorGlucose>.self, "sensor-glucose")
        let entries = NocturneMapping.glucoseEntries(from: page.data)

        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.first?.glucose, 210)
        XCTAssertEqual(entries.first?.trend, .flat)
        XCTAssertEqual(entries.first?.date.timeIntervalSince1970 ?? 0, 1_794_702_232.223, accuracy: 0.001)
        XCTAssertEqual(entries.first?.id, page.data.first?.id)
        XCTAssertTrue(entries.allSatisfy { $0.glucoseType == .sensor })
    }

    func testTrendArrowDecodesCaseAndSpaceInsensitively() {
        XCTAssertEqual(NocturneTrend(wire: "Flat"), .flat)
        XCTAssertEqual(NocturneTrend(wire: "flat"), .flat)
        XCTAssertEqual(NocturneTrend(wire: "SingleUp"), .singleUp)
        XCTAssertEqual(NocturneTrend(wire: "NOT COMPUTABLE"), .notComputable)
        XCTAssertNil(NocturneTrend(wire: "Sideways"), "an unknown arrow must not become a wrong one")
    }

    /// Every recorded record carries `mills`, but the model falls back to the ISO
    /// string: a record without it must still produce a reading at the right time.
    func testSensorGlucoseWithoutMillsUsesTheIsoTimestamp() throws {
        let json = #"{"data":[{"id":"no-mills","mgdl":123,"direction":"Flat","timestamp":"2026-11-15T00:23:52.223Z"}],"pagination":{"limit":1,"offset":0}}"#
        let page = try JSONDecoder().decode(NocturnePage<SensorGlucose>.self, from: Data(json.utf8))

        let record = try XCTUnwrap(page.data.first)
        XCTAssertNil(record.mills)
        XCTAssertEqual(try XCTUnwrap(record.date).timeIntervalSince1970, 1_794_702_232.223, accuracy: 0.001)
        XCTAssertEqual(record.glucoseMgdl, 123)
    }

    /// A tenant that reports only `mmol` still yields a mg/dL reading through the
    /// conversion the model documents.
    func testMmolOnlyRecordConvertsToMgdl() throws {
        let json = #"{"data":[{"id":"mmol-only","mmol":11.6,"mills":1794702232223}],"pagination":{"limit":1,"offset":0}}"#
        let page = try JSONDecoder().decode(NocturnePage<SensorGlucose>.self, from: Data(json.utf8))

        let record = try XCTUnwrap(page.data.first)
        XCTAssertNil(record.mgdl)
        XCTAssertEqual(try XCTUnwrap(record.glucoseMgdl), 11.6 * 18.0182, accuracy: 0.0001)
        let entry = try XCTUnwrap(NocturneMapping.glucoseEntries(from: page.data).first)
        XCTAssertEqual(entry.glucose, 11.6 * 18.0182, accuracy: 0.0001)
    }

    /// `data: null` and a missing `data` key both mean "no rows": an empty page,
    /// not a decoding failure that would take the whole fetch down.
    func testNullAndMissingDataDecodeAsEmptyPages() throws {
        let nullData = #"{"data":null,"pagination":{"limit":5,"offset":0}}"#
        let page = try JSONDecoder().decode(NocturnePage<SensorGlucose>.self, from: Data(nullData.utf8))
        XCTAssertTrue(page.data.isEmpty)
        XCTAssertEqual(page.pagination?.limit, 5)

        let missingData = #"{"pagination":{"limit":5,"offset":0}}"#
        let bare = try JSONDecoder().decode(NocturnePage<SensorGlucose>.self, from: Data(missingData.utf8))
        XCTAssertTrue(bare.data.isEmpty)
        XCTAssertTrue(NocturneMapping.glucoseEntries(from: bare.data).isEmpty)
    }

    // MARK: - APS snapshots

    func testApsSnapshotDecodesLoopValues() throws {
        let page = try decode(NocturnePage<ApsSnapshot>.self, "aps-snapshot")

        XCTAssertEqual(page.data.count, 2)
        let first = try XCTUnwrap(page.data.first)

        XCTAssertEqual(first.aidAlgorithm, "Trio")
        XCTAssertEqual(first.iob, 2.693)
        XCTAssertEqual(first.cob, 0)
        XCTAssertEqual(first.currentBg, 211)
        XCTAssertEqual(first.eventualBg, 107)
        XCTAssertNil(first.targetBg, "the tenant leaves targetBg null")

        XCTAssertEqual(page.data[1].iob, 2.642)
        XCTAssertEqual(page.data[1].eventualBg, 124)
    }

    func testForecastCurvesDecodeFromTheirJsonStrings() throws {
        let page = try decode(NocturnePage<ApsSnapshot>.self, "aps-snapshot")
        let first = page.data[0]

        // The wire holds these as strings containing a bare int array.
        XCTAssertEqual(first.predictedIob?.values.count, 42)
        XCTAssertEqual(first.predictedZt?.values.count, 23)
        XCTAssertEqual(first.predictedUam?.values.count, 44)
        XCTAssertNil(first.predictedCob, "predictedCobJson was null on these records")
        XCTAssertNil(first.predictedDefault, "predictedDefaultJson was null on these records")

        XCTAssertEqual(first.predictedIob?.values.first, 211)
        XCTAssertEqual(first.predictedStartMills, 1_794_702_250_800)
        XCTAssertEqual(try XCTUnwrap(first.predictedStart).timeIntervalSince1970, 1_794_702_250.800, accuracy: 0.001)
        XCTAssertEqual(first.predictedIob?.start, first.predictedStart, "every curve starts at the loop's origin")

        XCTAssertEqual(page.data[1].predictedIob?.values.count, 42)
        XCTAssertEqual(page.data[1].predictedZt?.values.count, 26)
        XCTAssertEqual(page.data[1].predictedUam?.values.count, 43)
    }

    /// The probe only ever saw bare integer arrays. The decoder also accepts an
    /// object array, which the model comment now claims and this pins down.
    func testForecastCurveAcceptsObjectPoints() {
        let forecast = NocturneForecast(
            jsonString: #"[{"value": 100}, {"glucose": 101.4}, {"note": "no number"}]"#,
            start: nil
        )

        XCTAssertEqual(forecast?.values, [100, 101], "value and glucose carry the point; a point with neither is skipped")
        XCTAssertNil(NocturneForecast(jsonString: "", start: nil))
        XCTAssertNil(NocturneForecast(jsonString: "not json", start: nil))
    }

    func testApsSnapshotMapsIntoExtraProperties() throws {
        let page = try decode(NocturnePage<ApsSnapshot>.self, "aps-snapshot")
        let extras = NocturneMapping.extras(aps: page.data[0], pump: nil, latestTempBasal: nil)

        XCTAssertEqual(extras.aid, .trio, "aidAlgorithm \"Trio\" selects the Trio extras")
        XCTAssertEqual(extras.iob, 2.693)
        XCTAssertEqual(extras.cob, 0)
        XCTAssertEqual(extras.eventualGlucose, 107)
        XCTAssertEqual(extras.basalRate, 0.75, "falls back to enactedRate when no temp basal is given")
        XCTAssertEqual(extras.forecasts.iob?.count, 42)
        XCTAssertEqual(extras.forecasts.zt?.count, 23)
        XCTAssertEqual(extras.forecasts.uam?.count, 44)
        XCTAssertNil(extras.forecasts.cob)
        XCTAssertEqual(extras.enactedAt, page.data[0].predictedStart, "the forecast origin is the loop's last run")
        XCTAssertNil(extras.glucoseTarget, "targetBg is null, so no target is claimed")
    }

    func testNoApsSnapshotProducesEmptyExtras() {
        let extras = NocturneMapping.extras(aps: nil, pump: nil, latestTempBasal: nil)
        XCTAssertEqual(extras.aid, .null)
        XCTAssertNil(extras.iob)
        XCTAssertNil(extras.cob)
        XCTAssertNil(extras.eventualGlucose)
        XCTAssertNil(extras.reason)
        XCTAssertNil(extras.forecasts.iob)
    }

    // MARK: - Pump snapshots

    func testPumpSnapshotDecodesState() throws {
        let page = try decode(NocturnePage<PumpSnapshot>.self, "pump-snapshot")

        XCTAssertEqual(page.data.count, 2)
        let first = try XCTUnwrap(page.data.first)
        XCTAssertEqual(first.reservoir, 26.4)
        XCTAssertEqual(first.batteryPercent, 100)
        XCTAssertEqual(first.suspended, false)
        XCTAssertEqual(first.bolusing, false)
        XCTAssertEqual(first.pumpStatus, "normal")
        XCTAssertEqual(try XCTUnwrap(first.date).timeIntervalSince1970, 1_794_702_238.916, accuracy: 0.001)
    }

    // MARK: - Treatments

    func testBolusesDecodeAmountsAndKinds() throws {
        let page = try decode(NocturnePage<Bolus>.self, "boluses")

        XCTAssertEqual(page.data.count, 3)
        XCTAssertEqual(page.data.map(\.insulin), [0.05, 0.15, 0.5])
        XCTAssertNil(page.data[0].programmed, "programmed is null on the wire")
        XCTAssertNil(page.data[0].delivered, "delivered is null on the wire")
        XCTAssertEqual(page.data[0].deliveredInsulin, 0.05, "the amount falls back to insulin")
        XCTAssertEqual(page.data.map(\.kind), ["Algorithm", "Algorithm", "Manual"])
        XCTAssertEqual(page.data.map(\.automatic), [true, true, false])
        XCTAssertEqual(try XCTUnwrap(page.data[0].date).timeIntervalSince1970, 1_794_702_246.382, accuracy: 0.001)
    }

    func testTempBasalsDecodeRateOriginAndWindow() throws {
        let page = try decode(NocturnePage<TempBasal>.self, "temp-basals")

        XCTAssertEqual(page.data.count, 3)
        XCTAssertEqual(page.data.map(\.rate), [0.75, 2.0, 0.7])
        XCTAssertNil(page.data[0].scheduledRate)
        XCTAssertNil(page.data[0].percent)
        XCTAssertEqual(page.data[0].origin, 0, "origin is an int on the wire")
        XCTAssertEqual(page.data[0].rateFromSchedule, false)

        let first = page.data[0]
        XCTAssertEqual(first.startMills, 1_794_702_244_535)
        XCTAssertEqual(first.endMills, 1_794_704_044_535)
        XCTAssertEqual(try XCTUnwrap(first.duration), 1_800, accuracy: 0.5, "a thirty-minute temp basal")
        XCTAssertEqual(try XCTUnwrap(first.startDate).timeIntervalSince1970, 1_794_702_244.535, accuracy: 0.001)
    }

    func testCarbsDecode() throws {
        let page = try decode(NocturnePage<CarbIntake>.self, "carb-intake")

        XCTAssertEqual(page.data.count, 2)
        XCTAssertEqual(page.data.map(\.carbs), [55, 35])
        XCTAssertNil(page.data[0].absorptionTime)
        XCTAssertEqual(try XCTUnwrap(page.data[0].date).timeIntervalSince1970, 1_794_684_915.029, accuracy: 0.001)
    }

    // MARK: - Empty page

    func testEmptyPageDecodesWithoutThrowing() throws {
        let page = try decode(NocturnePage<SensorGlucose>.self, "empty-page")

        XCTAssertTrue(page.data.isEmpty)
        XCTAssertEqual(page.pagination?.limit, 5)
        XCTAssertTrue(NocturneMapping.glucoseEntries(from: page.data).isEmpty)
    }
}