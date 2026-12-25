//
//  WatchController.swift
//  JustNow
//

import Foundation

/// Starts and stops Watch from its settings. Watch runs only when the mode
/// includes it (`watchEnabled`), beside the rewind capture loop and without
/// sharing any state with it.
final class WatchController {
    private var tasks: [Task<Void, Never>] = []
    private var endpoint: WatchEndpoint?

    static func startIfEnabled(
        settings: WatchSettings = .load(),
        diagnostics: any DiagnosticsLogSink = DiagnosticsLog.shared,
        onStatusChange: @escaping @MainActor @Sendable (WatchStatus) -> Void = { _ in }
    ) -> WatchController? {
        guard settings.isEnabled else { return nil }
        let controller = WatchController()
        controller.start(settings: settings, diagnostics: diagnostics, onStatusChange: onStatusChange)
        return controller
    }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        endpoint?.stop()
        endpoint = nil
    }

    private func start(
        settings: WatchSettings,
        diagnostics: any DiagnosticsLogSink,
        onStatusChange: @escaping @MainActor @Sendable (WatchStatus) -> Void
    ) {
        let log: @Sendable (String) -> Void = { message in
            Task { @MainActor in diagnostics.log("Watch", message) }
        }
        var channels: [any WatchAlertChannel] = []
        if let topic = settings.ntfyTopic {
            channels.append(NtfyAlertChannel(server: settings.ntfyServer, topic: topic))
        }
        let endpoint = settings.endpoint.flatMap { makeEndpoint($0, diagnostics: diagnostics) }
        let engine = WatchEngine(
            settings: settings,
            channels: channels,
            auditLog: .live,
            endpointIsListening: { endpoint?.isListening ?? false },
            onStatusChange: { status in
                Task { @MainActor in onStatusChange(status) }
            },
            log: log
        )

        var responsePath = "none"
        if let endpoint, let endpointSettings = settings.endpoint {
            endpoint.start(
                handler: { command in await engine.press(command, source: "endpoint") },
                onFailure: { log("Endpoint is not listening: \($0)") }
            )
            self.endpoint = endpoint
            responsePath = "endpoint(\(endpointSettings.binding.rawValue):\(endpointSettings.port))"
        } else if settings.endpoint == nil, let replyTopic = settings.ntfyReplyTopic {
            let listener = NtfyReplyListener(server: settings.ntfyServer, topic: replyTopic)
            tasks.append(Task.detached(priority: .utility) {
                await listener.run { command in
                    _ = await engine.press(command, source: "ntfy-reply")
                }
            })
            responsePath = "ntfy-reply"
        }
        tasks.append(Task.detached(priority: .utility) { await engine.run() })
        diagnostics.log(
            "Watch",
            "Started processes=\(settings.processNames.count) alerts=\(channels.isEmpty ? "none" : "ntfy") responses=\(responsePath) remotePressProcesses=\(settings.remotePressProcessNames.count)"
        )
    }

    private func makeEndpoint(
        _ settings: WatchSettings.Endpoint,
        diagnostics: any DiagnosticsLogSink
    ) -> WatchEndpoint? {
        // Fail closed: with the chosen interface down there is no endpoint, not a wider one.
        guard let address = settings.binding.address() else {
            diagnostics.log("Watch", "Endpoint not started: no \(settings.binding.rawValue) address")
            return nil
        }
        do {
            return try WatchEndpoint(address: address, port: settings.port, token: settings.token)
        } catch {
            diagnostics.log("Watch", "Endpoint not started: \(DiagnosticsLogFormat.describe(error))")
            return nil
        }
    }
}
