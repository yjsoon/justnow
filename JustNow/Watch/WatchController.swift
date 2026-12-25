//
//  WatchController.swift
//  JustNow
//

import Foundation

/// Starts and stops Watch mode from its settings. Watch is off unless
/// `watchEnabled` is set, and it runs beside the rewind capture loop without
/// sharing any state with it.
final class WatchController {
    private var tasks: [Task<Void, Never>] = []
    private var endpoint: WatchEndpoint?

    static func startIfEnabled(
        settings: WatchSettings = .load(),
        diagnostics: any DiagnosticsLogSink = DiagnosticsLog.shared
    ) -> WatchController? {
        guard settings.isEnabled else { return nil }
        let controller = WatchController()
        controller.start(settings: settings, diagnostics: diagnostics)
        return controller
    }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        endpoint?.stop()
        endpoint = nil
    }

    private func start(settings: WatchSettings, diagnostics: any DiagnosticsLogSink) {
        var channels: [any WatchAlertChannel] = []
        if let topic = settings.ntfyTopic {
            channels.append(NtfyAlertChannel(server: settings.ntfyServer, topic: topic))
        }
        let engine = WatchEngine(
            settings: settings,
            channels: channels,
            auditLog: .live,
            log: { message in
                Task { @MainActor in diagnostics.log("Watch", message) }
            }
        )
        tasks.append(Task.detached(priority: .utility) { await engine.run() })

        var responsePath = "none"
        if let endpointSettings = settings.endpoint {
            responsePath = startEndpoint(endpointSettings, engine: engine, diagnostics: diagnostics)
        } else if let replyTopic = settings.ntfyReplyTopic {
            let listener = NtfyReplyListener(server: settings.ntfyServer, topic: replyTopic)
            tasks.append(Task.detached(priority: .utility) {
                await listener.run { command in
                    _ = await engine.press(command, source: "ntfy-reply")
                }
            })
            responsePath = "ntfy-reply"
        }
        diagnostics.log(
            "Watch",
            "Started processes=\(settings.processNames.count) alerts=\(channels.isEmpty ? "none" : "ntfy") responses=\(responsePath) remotePressProcesses=\(settings.remotePressProcessNames.count)"
        )
    }

    private func startEndpoint(
        _ settings: WatchSettings.Endpoint,
        engine: WatchEngine,
        diagnostics: any DiagnosticsLogSink
    ) -> String {
        // Fail closed: with the chosen interface down there is no endpoint, not a wider one.
        guard let address = settings.binding.address() else {
            diagnostics.log("Watch", "Endpoint not started: no \(settings.binding.rawValue) address")
            return "none"
        }
        do {
            let endpoint = try WatchEndpoint(address: address, port: settings.port, token: settings.token) { command in
                await engine.press(command, source: "endpoint")
            }
            endpoint.start()
            self.endpoint = endpoint
            return "endpoint(\(settings.binding.rawValue):\(settings.port))"
        } catch {
            diagnostics.log("Watch", "Endpoint not started: \(DiagnosticsLogFormat.describe(error))")
            return "none"
        }
    }
}
