//
//  DiagnosticsLog.swift
//  JustNow
//

import CoreGraphics
import Foundation

/// Injectable diagnostics destination, so tests can capture log lines.
protocol DiagnosticsLogSink: AnyObject {
    func log(_ category: String, _ message: String)
}

extension DiagnosticsLog: DiagnosticsLogSink {}

/// Pure formatting and rotation decisions for the diagnostics log.
nonisolated enum DiagnosticsLogFormat {
    /// Keeps the log plus its one rotated predecessor around 1 MB combined —
    /// months of lifecycle events, and small enough to attach to a bug report.
    static let maximumFileSize = 512 * 1024

    static func line(timestamp: String, category: String, message: String) -> String {
        "\(timestamp) [\(category)] \(message)\n"
    }

    static func shouldRotate(fileSize: Int, maximumSize: Int = maximumFileSize) -> Bool {
        fileSize >= maximumSize
    }

    /// os_log lines only carry `localizedDescription`, which for ScreenCaptureKit
    /// TCC failures hides the error domain/code needed to tell transient OS
    /// denials apart from real permission revocations.
    static func describe(_ error: Error) -> String {
        if let databaseError = error as? FrameDatabaseError {
            // Stored values, SQL and filesystem paths do not belong in diagnostics.
            switch databaseError {
            case .sqlite(_, let code):
                let primaryCode = code.map { String($0 & 0xff) } ?? "unknown"
                return "FrameDatabaseError.sqlite(primaryCode=\(primaryCode))"
            case .unsupportedSchema(let version):
                return "FrameDatabaseError.unsupportedSchema(version=\(version))"
            default:
                return "FrameDatabaseError.validationFailure"
            }
        }
        if let textCacheError = error as? TextCacheError {
            switch textCacheError {
            case .sqlite(_, let code):
                let primaryCode = code.map { String($0 & 0xff) } ?? "unknown"
                return "TextCacheError.sqlite(primaryCode=\(primaryCode))"
            }
        }
        if let frameStoreError = error as? FrameStoreError {
            switch frameStoreError {
            case .directoryCreationFailed: return "FrameStoreError.directoryCreationFailed"
            case .imageEncodingFailed: return "FrameStoreError.imageEncodingFailed"
            case .imageDecodingFailed: return "FrameStoreError.imageDecodingFailed"
            case .fileNotFound: return "FrameStoreError.fileNotFound"
            case .database: return "FrameStoreError.database"
            case .frameAlreadyExists: return "FrameStoreError.frameAlreadyExists"
            case .recovery: return "FrameStoreError.recovery"
            case .storeInUse: return "FrameStoreError.storeInUse"
            case .noActiveCaptureSession: return "FrameStoreError.noActiveCaptureSession"
            case .staleCaptureObservation: return "FrameStoreError.staleCaptureObservation"
            case .promotionConflict: return "FrameStoreError.promotionConflict"
            case .clearIncomplete(let paths): return "FrameStoreError.clearIncomplete(count=\(paths.count))"
            }
        }
        let nsError = error as NSError
        return "\(nsError.localizedDescription) [\(nsError.domain) code=\(nsError.code)]"
    }
}

/// Snapshot of the system conditions that matter when screenshot capture fails,
/// so a failure line records whether TCC actually said no and whether the screen
/// was locked at that moment.
enum CaptureSystemState {
    static func summary() -> String {
        let preflight = CGPreflightScreenCaptureAccess()
        let locked = isScreenLocked()
        let thermal = thermalLabel(ProcessInfo.processInfo.thermalState)
        return "tccPreflight=\(preflight) screenLocked=\(locked) thermal=\(thermal)"
    }

    static func isScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}

/// Appends timestamped lines to ~/Library/Logs/JustNow/diagnostics.log so capture
/// stops and permission churn can be reviewed after the fact. os_log info lines
/// are not reliably persisted, and OS betas are exactly when we need a durable
/// record that survives log rotation.
final class DiagnosticsLog: @unchecked Sendable {
    static let shared = DiagnosticsLog(directory: sharedDirectory)

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/JustNow", isDirectory: true)
    }

    /// Unit tests are hosted inside the app, so production code they exercise
    /// would otherwise append synthetic lines to (and rotate) the user's real
    /// diagnostics log.
    static var sharedDirectory: URL {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil else {
            return defaultDirectory
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("JustNowTests-Diagnostics", isDirectory: true)
    }

    private let queue = DispatchQueue(label: "sg.tk.JustNow.diagnostics", qos: .utility)
    let fileURL: URL
    private let rotatedFileURL: URL
    private let dateFormatter: DateFormatter

    init(directory: URL = DiagnosticsLog.defaultDirectory) {
        fileURL = directory.appendingPathComponent("diagnostics.log")
        rotatedFileURL = directory.appendingPathComponent("diagnostics.log.1")
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter = formatter
    }

    func log(_ category: String, _ message: String) {
        let timestamp = Date()
        queue.async { [self] in
            append(
                DiagnosticsLogFormat.line(
                    timestamp: dateFormatter.string(from: timestamp),
                    category: category,
                    message: message
                )
            )
        }
    }

    func logSessionStart() {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        log("App", "JustNow \(version) (\(build)) launched on macOS \(os); \(CaptureSystemState.summary())")
    }

    // MARK: - Private (file IO, always on `queue`)

    private func append(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            rotateIfNeeded(fileManager: fileManager)
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: fileURL)
            }
        } catch {
            // Diagnostics must never take the app down; drop the line.
        }
    }

    private func rotateIfNeeded(fileManager: FileManager) {
        let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path)
        guard let size = attributes?[.size] as? Int,
              DiagnosticsLogFormat.shouldRotate(fileSize: size) else { return }
        try? fileManager.removeItem(at: rotatedFileURL)
        try? fileManager.moveItem(at: fileURL, to: rotatedFileURL)
    }
}
