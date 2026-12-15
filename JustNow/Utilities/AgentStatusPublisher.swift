//
//  AgentStatusPublisher.swift
//  JustNow
//

import Darwin
import Foundation

extension CaptureStatus {
    /// Stable token for the local agent status file. Menu copy can change
    /// without changing this value.
    var agentStatusToken: String {
        switch self {
        case .active: "active"
        case .starting: "starting"
        case .resuming: "resuming"
        case .restarting: "restarting"
        case .awaitingPermission: "awaitingPermission"
        case .noPermission: "noPermission"
        case .restartRequired: "restartRequired"
        case .sleeping: "sleeping"
        case .screenOff: "screenOff"
        case .recovering: "recovering"
        case .error: "error"
        case .failed: "failed"
        case .stopped: "stopped"
        case .captureHelpNeeded: "captureHelpNeeded"
        case .screenLocked: "screenLocked"
        case .sessionInactive: "sessionInactive"
        case .pausedForOverlay: "pausedForOverlay"
        case .pausedByUser: "pausedByUser"
        }
    }

    /// True only while capture is running or a start is in progress.
    /// Permission and pause states stay off even when the menu glyph is active.
    var agentRecordingOn: Bool {
        switch self {
        case .active, .starting, .resuming, .restarting:
            true
        case .awaitingPermission, .noPermission, .restartRequired, .sleeping,
             .screenOff, .recovering, .error, .failed, .stopped, .captureHelpNeeded,
             .screenLocked, .sessionInactive, .pausedForOverlay, .pausedByUser:
            false
        }
    }
}

/// No-content snapshot an agent on this Mac can read. It must not carry OCR
/// text, frame identifiers, filenames, or paths.
nonisolated struct AgentStatusSnapshot: Equatable, Sendable {
    static let filename = "agent-status.json"
    static let version = 1

    var updatedAt: Date
    var captureStatus: String
    var recording: String
    var screenRecordingPermission: String
    var appVersion: String
    var appBuild: String

    static func make(
        captureStatus: CaptureStatus,
        hasScreenRecordingPermission: Bool,
        updatedAt: Date,
        appVersion: String,
        appBuild: String
    ) -> AgentStatusSnapshot {
        AgentStatusSnapshot(
            updatedAt: updatedAt,
            captureStatus: captureStatus.agentStatusToken,
            recording: captureStatus.agentRecordingOn ? "on" : "off",
            screenRecordingPermission: hasScreenRecordingPermission ? "granted" : "notGranted",
            appVersion: appVersion,
            appBuild: appBuild
        )
    }

    func jsonData() throws -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let object: [String: Any] = [
            "version": Self.version,
            "updatedAt": formatter.string(from: updatedAt),
            "captureStatus": captureStatus,
            "recording": recording,
            "screenRecordingPermission": screenRecordingPermission,
            "appVersion": appVersion,
            "appBuild": appBuild,
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

/// Writes `agent-status.json` into the history directory. Publication never
/// affects capture: failures are dropped, and symlinks are not followed.
nonisolated final class AgentStatusPublisher: @unchecked Sendable {
    private let directory: URL
    private let fileManager: FileManager
    private let now: @Sendable () -> Date
    private let appVersion: String
    private let appBuild: String
    private let queue = DispatchQueue(label: "sg.tk.JustNow.agent-status", qos: .utility)

    init(
        directory: URL,
        appVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
        appBuild: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
        fileManager: FileManager = .default,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.directory = directory
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.fileManager = fileManager
        self.now = now
    }

    func publish(captureStatus: CaptureStatus, hasScreenRecordingPermission: Bool) {
        let snapshot = AgentStatusSnapshot.make(
            captureStatus: captureStatus,
            hasScreenRecordingPermission: hasScreenRecordingPermission,
            updatedAt: now(),
            appVersion: appVersion,
            appBuild: appBuild
        )
        queue.async { [weak self] in
            self?.write(snapshot)
        }
    }

    func flushForTesting() {
        queue.sync {}
    }

    private func write(_ snapshot: AgentStatusSnapshot) {
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: PrivateStorageProtection.ownerOnlyDirectoryAttributes
            )
            guard !FrameStoreFile.isSymbolicLink(at: directory) else { return }
            PrivateStorageProtection.apply(to: directory)
            let data = try snapshot.jsonData()
            try writeAtomically(
                data,
                to: directory.appendingPathComponent(AgentStatusSnapshot.filename)
            )
        } catch {
            return
        }
    }

    private func writeAtomically(_ data: Data, to destination: URL) throws {
        guard !FrameStoreFile.isSymbolicLink(at: destination) else { return }
        let temporary = directory.appendingPathComponent(".agent-status.\(UUID().uuidString).tmp")
        guard !FrameStoreFile.isSymbolicLink(at: temporary) else { return }

        let descriptor = Darwin.open(
            temporary.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }

        var writeFailed = false
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var written = 0
            while written < buffer.count {
                let result = Darwin.write(descriptor, base.advanced(by: written), buffer.count - written)
                if result <= 0 {
                    writeFailed = true
                    return
                }
                written += result
            }
        }
        let modeFailed = Darwin.fchmod(descriptor, S_IRUSR | S_IWUSR) != 0
        Darwin.close(descriptor)
        if writeFailed || modeFailed {
            try? fileManager.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }

        // Re-check immediately before replace. rename(2) would swap out a
        // symlink rather than follow it; leaving the link in place is safer.
        guard !FrameStoreFile.isSymbolicLink(at: destination) else {
            try? fileManager.removeItem(at: temporary)
            return
        }
        if Darwin.rename(temporary.path, destination.path) != 0 {
            try? fileManager.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
