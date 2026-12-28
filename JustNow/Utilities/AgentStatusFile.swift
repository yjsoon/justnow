import Foundation

/// Writes `agent-status.json` for the local MCP server (`Scripts/justnow-mcp.py`).
/// The file must never carry screen text, frame identifiers, or paths.
nonisolated enum AgentStatusFile {
    static let filename = "agent-status.json"
    private static let queue = DispatchQueue(label: "sg.tk.JustNow.agent-status", qos: .utility)

    /// Publication never affects capture: it runs off the main thread and failures are dropped.
    static func publish(_ status: CaptureStatus, hasScreenRecordingPermission: Bool, in directory: URL) {
        queue.async {
            try? write(status, hasScreenRecordingPermission: hasScreenRecordingPermission, in: directory)
        }
    }

    static func write(_ status: CaptureStatus, hasScreenRecordingPermission: Bool, in directory: URL) throws {
        let recordingStatuses: [CaptureStatus] = [.active, .starting, .resuming, .restarting]
        let info = Bundle.main.infoDictionary
        let object: [String: Any] = [
            // Lets the server tell this launch's snapshot from one an earlier launch left.
            "processIdentifier": Int(ProcessInfo.processInfo.processIdentifier),
            "captureStatus": String(describing: status),
            "recording": recordingStatuses.contains(status),
            "screenRecordingPermission": hasScreenRecordingPermission,
            "updatedAt": ISO8601DateFormatter().string(from: Date()),
            "appVersion": info?["CFBundleShortVersionString"] as? String ?? "unknown",
            "appBuild": info?["CFBundleVersion"] as? String ?? "unknown",
        ]
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: PrivateStorageProtection.ownerOnlyDirectoryAttributes
        )
        try JSONSerialization.data(withJSONObject: object)
            .write(to: directory.appendingPathComponent(filename), options: .atomic)
    }
}
