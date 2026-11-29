//
//  DebugLogger.swift
//  GlucoseBar
//
//  Created by Andreas Stokholm on 2026-06-12.
//

import Foundation
import OSLog

// MARK: - DebugLogger

final class DebugLogger: @unchecked Sendable {

    static let shared = DebugLogger()

    private let queue = DispatchQueue(label: "tools.t1d.GlucoseBar.debugLogger")
    private var fileHandle: FileHandle?
    private var bytesWritten = 0
    private(set) var currentLogURL: URL?

    /// Each file is capped, not just the number of them: debug mode logs at a few
    /// KB/s, so a count-only rule let one file reach 600 MB and the directory
    /// 1.8 GB, which is how build 118 ended up aborting on a full disk.
    private let maxLogFileBytes = 25 * 1024 * 1024
    /// Files kept in total, the live one included, so the directory stays ~250 MB.
    private let maxLogFiles = 10

    private init() {}

    // MARK: - Public API

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: "debugMode")
    }

    /// Opens a fresh debug.log, archiving any existing one with a datestamp.
    func enable() {
        queue.async { [weak self] in
            self?.openLog()
        }
    }

    /// Flushes and closes the current log file.
    func disable() {
        queue.async { [weak self] in
            self?.closeLog()
        }
    }

    /// Write a message to the log file if debug mode is active.
    static func log(_ message: String, category: String, level: OSLogType) {
        guard shared.isEnabled else { return }
        shared.queue.async {
            shared.write(message, category: category, level: level)
        }
    }

    // MARK: - Private helpers

    private func logsDirectory() -> URL? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        let dir = appSupport
            .appendingPathComponent("tools.t1d.GlucoseBar", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func openLog() {
        guard let dir = logsDirectory() else { return }

        let live = dir.appendingPathComponent("debug.log")

        // Archive any existing session file
        if FileManager.default.fileExists(atPath: live.path) {
            archiveExistingLog(live, in: dir)
        }

        startNewLog(at: live, in: dir)
    }

    /// Opens a fresh file and writes its header. Shared by the first open of a
    /// session and by every rotation, so the two cannot drift apart.
    private func startNewLog(at live: URL, in dir: URL) {
        FileManager.default.createFile(atPath: live.path, contents: nil)

        guard let handle = try? FileHandle(forWritingTo: live) else { return }
        fileHandle = handle
        currentLogURL = live
        bytesWritten = 0

        // The header always records the running build's identity, so a log
        // pasted into an issue can be tied to a version without guessing.
        let header = "--- GlucoseBar \(Bundle.main.appVersionLong) (\(Bundle.main.appBuild)) · \(DistributionChannel.detect().displayName) · macOS \(osVersionString()) · debug log opened \(isoNow()) ---\n"
        let sources = "--- Active sources: \(sourceSummary()) ---\n"
        write(header)
        write(sources)

        pruneOldLogs(in: dir)
    }

    /// Moves the live file aside under a datestamp. The handle has to be closed
    /// first, or writes would follow the file into the archive.
    private func archiveExistingLog(_ live: URL, in dir: URL) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")   // Windows-safe filename
        let archive = dir.appendingPathComponent("debug-\(timestamp).log")
        try? FileManager.default.moveItem(at: live, to: archive)
    }

    /// Starts the next file once the current one reaches the cap. The caller
    /// holds the queue, so no write can land in the file while it is moved.
    private func rotateIfNeeded() {
        guard bytesWritten >= maxLogFileBytes, let live = currentLogURL else { return }
        let dir = live.deletingLastPathComponent()

        try? fileHandle?.close()
        fileHandle = nil
        currentLogURL = nil
        archiveExistingLog(live, in: dir)
        startNewLog(at: live, in: dir)
    }

    private func pruneOldLogs(in dir: URL) {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        let archives = contents
            .filter { $0.lastPathComponent.hasPrefix("debug-") && $0.pathExtension == "log" }
            .sorted { url1, url2 in
                let d1 = (try? url1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let d2 = (try? url2.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return d1 > d2
            }

        // The live file is the tenth, so nine archives are kept alongside it.
        let keep = maxLogFiles - 1
        for url in archives.dropFirst(keep) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func closeLog() {
        guard fileHandle != nil else { return }
        write("--- GlucoseBar debug log closed \(isoNow()) ---\n")
        closeLogFile()
    }

    private func write(_ message: String, category: String, level: OSLogType) {
        guard fileHandle != nil else { return }
        let levelTag: String
        switch level {
        case .debug:   levelTag = "DEBUG  "
        case .info:    levelTag = "INFO   "
        case .error:   levelTag = "ERROR  "
        case .fault:   levelTag = "FAULT  "
        default:       levelTag = "NOTICE "
        }
        // Redacted on the way to disk as well as in `Logger.dlog`: this file is
        // the artefact users attach to public issue reports, so it has to be safe
        // even for a caller that bypasses the logging extension.
        let line = "\(isoNow()) [\(levelTag)] [\(category)] \(LogRedactor.redact(message))\n"
        write(line)
    }

    /// Appends one formatted record, rotating first if the current file is at
    /// its cap.
    ///
    /// This goes through the throwing API deliberately. `FileHandle.write(_:)`
    /// raises an *Objective-C* exception when the write syscall fails — disk
    /// full, volume pulled — and Swift cannot catch that: it unwinds straight off
    /// the logging queue and aborts the process. That is how build 118 died on
    /// 2026-11-28: SIGABRT on this very queue, mid-line, on a full disk.
    /// A failed write now drops the file sink for the rest of the session
    /// instead; OSLog still receives every line.
    private func write(_ text: String) {
        guard fileHandle != nil else { return }
        rotateIfNeeded()
        guard let handle = fileHandle else { return }

        let data = Data(text.utf8)
        do {
            try handle.write(contentsOf: data)
            bytesWritten += data.count
        } catch {
            closeLogFile()
        }
    }

    /// Drops the file sink, after the closing line or after a write has failed.
    /// `currentLogURL` stays set either way: the file is still on disk, and the
    /// debug settings pane points users at it.
    private func closeLogFile() {
        try? fileHandle?.close()
        fileHandle = nil
        bytesWritten = 0
    }

    private func isoNow() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date())
    }

    private func osVersionString() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// "0: My CGM, 1: Desk" for the persisted source list, or "none" before
    /// the first source has been registered. SourceManager stores the ids as
    /// JSON-encoded `[String]` data (not a native array), hence the decode.
    private func sourceSummary() -> String {
        guard let data = UserDefaults.standard.data(forKey: "sourceIds"),
              let ids = try? JSONDecoder().decode([String].self, from: data),
              !ids.isEmpty else {
            return "none"
        }
        return ids.enumerated().map { index, id in
            let name = UserDefaults.standard.string(forKey: "\(id).sourceName") ?? "Unnamed"
            return "\(index): \(name)"
        }.joined(separator: ", ")
    }
}

// MARK: - Logger extension

extension Logger {
    /// Logs to OSLog and, when debug mode is enabled, also writes to the debug log file.
    func dlog(_ message: String, category: String, level: OSLogType = .default) {
        // The single choke point for both sinks. Everything the app logs goes
        // through here, so credentials and personal data are stripped once, for
        // OSLog and for the log file that gets attached to public issue reports.
        let message = LogRedactor.redact(message)
        switch level {
        case .debug:
            self.debug("\(message, privacy: .public)")
        case .error:
            self.error("\(message, privacy: .public)")
        case .fault:
            self.fault("\(message, privacy: .public)")
        case .info:
            self.info("\(message, privacy: .public)")
        default:
            self.notice("\(message, privacy: .public)")
        }
        DebugLogger.log(message, category: category, level: level)
    }
}
