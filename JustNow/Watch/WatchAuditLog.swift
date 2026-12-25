//
//  WatchAuditLog.swift
//  JustNow
//

import Foundation

/// Records every remote press with a screenshot of the prompt taken just before
/// it, so the owner can review what was approved while they were away. Entries
/// hold prompt text and images, so they live in the app's private storage.
nonisolated struct WatchAuditLog: Sendable {
    struct Entry: Codable, Equatable {
        let date: Date
        let processName: String
        let question: String
        let button: String?
        let result: String
        let method: String?
        /// How the press arrived: `endpoint` or `ntfy-reply`.
        let source: String
        var screenshot: String?
    }

    let directory: URL

    static var live: WatchAuditLog {
        WatchAuditLog(directory: PrivateStorageProtection.defaultStorageDirectory
            .appendingPathComponent("Watch", isDirectory: true))
    }

    var logURL: URL { directory.appendingPathComponent("remote-presses.jsonl") }

    func record(_ entry: Entry, screenshotPNG: Data?) {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: PrivateStorageProtection.ownerOnlyDirectoryAttributes
            )
            var entry = entry
            if let screenshotPNG {
                let name = "press-\(Int(entry.date.timeIntervalSince1970 * 1000)).png"
                try screenshotPNG.write(to: directory.appendingPathComponent(name), options: .atomic)
                entry.screenshot = name
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var line = try encoder.encode(entry)
            line.append(0x0A)
            if let handle = try? FileHandle(forWritingTo: logURL) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } else {
                try line.write(to: logURL)
            }
        } catch {
            // An unwritable log must not block the press; the diagnostics log still records it.
        }
    }
}
