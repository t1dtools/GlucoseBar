//
//  SymbolNameTests.swift
//  GlucoseBarTests
//

import AppKit
import XCTest
@testable import GlucoseBar

/// SF Symbol names are stringly typed. A name that does not exist renders as
/// nothing and only shows up at runtime as
/// `No symbol named 'x' found in system symbol set` — which is how
/// `gearshape.badge.exclamationmark` (no `gearshape.badge.*` variant exists)
/// reached a release.
///
/// This walks the sources for every name the app can ask for and checks two
/// things: the running system resolves it, and it existed on the oldest macOS the
/// app supports. The second one matters because a symbol introduced in a newer
/// release resolves on the machine that built the app and silently fails on the
/// oldest supported Mac.
final class SymbolNameTests: XCTestCase {

    func testEveryReferencedSymbolNameResolvesOnThisSystem() throws {
        let names = try referencedSymbolNames()

        XCTAssertFalse(names.isEmpty, "found no symbol names at all — the extraction broke")

        let unresolved = names
            .filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }
            .sorted()

        XCTAssertTrue(
            unresolved.isEmpty,
            "these SF Symbol names do not exist and will render as nothing:\n  \(unresolved.joined(separator: "\n  "))"
        )
    }

    func testEveryReferencedSymbolNameExistsOnTheSupportedSystem() throws {
        let table = try symbolAvailabilityTable()
        let names = try referencedSymbolNames()

        // LSMinimumSystemVersion is the deployment target the app was built for.
        guard let minimum = Bundle.main.infoDictionary?["LSMinimumSystemVersion"] as? String else {
            throw XCTSkip("could not read LSMinimumSystemVersion from the app bundle")
        }

        var tooNew: [String] = []
        for name in names.sorted() {
            guard let year = table.symbols[name],
                  let introduced = table.macOSVersion(forYear: year) else { continue }
            if compare(introduced, minimum) == .orderedDescending {
                tooNew.append("\(name) needs macOS \(introduced), the app supports \(minimum)")
            }
        }

        XCTAssertTrue(
            tooNew.isEmpty,
            "these symbols are newer than the deployment target:\n  \(tooNew.joined(separator: "\n  "))"
        )
    }

    // MARK: - Extraction

    /// Every symbol name the app can ask for: the literals in `Image(systemName:)`
    /// call sites, plus the symbol picker's curated list.
    private func referencedSymbolNames() throws -> Set<String> {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // GlucoseBarTests
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("GlucoseBar")

        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        )

        var names: Set<String> = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)

            for line in text.components(separatedBy: .newlines) where line.contains("systemName:") {
                names.formUnion(symbolLikeLiterals(in: line))
            }

            // The picker's `private let symbols: [String] = [...]`, which is the
            // only place symbol names are used as data rather than inline.
            if let start = text.range(of: "symbols: [String] = [") {
                names.formUnion(symbolLikeLiterals(in: String(text[start.upperBound...].prefix(2000))))
            }
        }

        return names
    }

    /// Quoted literals that look like SF Symbol names — lowercase and
    /// dot-separated — so other strings on the same line are ignored.
    private func symbolLikeLiterals(in text: String) -> Set<String> {
        let pattern = "\"([a-z][a-z0-9]*(?:\\.[a-z0-9]+)*)\""
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        let source = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
        return Set(matches.map { source.substring(with: $0.range(at: 1)) })
    }

    // MARK: - Availability table

    private struct AvailabilityTable {
        let symbols: [String: String]
        let years: [String: [String: String]]

        func macOSVersion(forYear year: String) -> String? {
            years[year]?["macOS"]
        }
    }

    /// CoreGlyphs ships the name → SF Symbols release table. Only used for the
    /// deployment-target check, so an unreadable table skips rather than fails.
    private func symbolAvailabilityTable() throws -> AvailabilityTable {
        let path = "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/name_availability.plist"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let symbols = plist["symbols"] as? [String: String],
              let years = plist["year_to_release"] as? [String: [String: String]] else {
            throw XCTSkip("the SF Symbol availability table is not readable on this machine")
        }
        return AvailabilityTable(symbols: symbols, years: years)
    }

    /// Compares dotted version strings numerically, so "14.0" < "26.0".
    private func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let right = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}
