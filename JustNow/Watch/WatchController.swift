//
//  WatchController.swift
//  JustNow
//

import Foundation
import os

/// Starts and stops Watch from its settings. Watch runs only when the mode
/// includes it (`watchEnabled`), beside the rewind capture loop and without
/// sharing any state with it.
final class WatchController {
    private static let endpointRetryInterval: Duration = .seconds(10)

    private var tasks: [Task<Void, Never>] = []
    private var endpointSettings: WatchSettings.Endpoint?
    /// The engine asks from its own actor whether the endpoint is up.
    private let endpoint = OSAllocatedUnfairLock<WatchEndpoint?>(initialState: nil)
    private var endpointProblem: String?
    private var diagnostics: any DiagnosticsLogSink = DiagnosticsLog.shared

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

    /// Nil when the endpoint is turned off.
    var endpointStatus: WatchEndpointStatus? {
        guard let endpointSettings else { return nil }
        if endpoint.withLock({ $0?.isListening ?? false }), let address = endpointSettings.binding.address() {
            return .listening(address: address, port: endpointSettings.port)
        }
        return .notListening(reason: endpointProblem ?? "Starting")
    }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        endpointSettings = nil
        endpoint.withLock { endpoint in
            endpoint?.stop()
            endpoint = nil
        }
    }

    private func start(
        settings: WatchSettings,
        diagnostics: any DiagnosticsLogSink,
        onStatusChange: @escaping @MainActor @Sendable (WatchStatus) -> Void
    ) {
        self.diagnostics = diagnostics
        let log: @Sendable (String) -> Void = { message in
            Task { @MainActor in diagnostics.log("Watch", message) }
        }
        var channels: [any WatchAlertChannel] = []
        if let topic = settings.ntfyTopic {
            channels.append(NtfyAlertChannel(server: settings.ntfyServer, topic: topic))
        }
        let engine = WatchEngine(
            settings: settings,
            channels: channels,
            auditLog: .live,
            endpointIsListening: { [endpoint] in endpoint.withLock { $0?.isListening ?? false } },
            onStatusChange: { status in
                Task { @MainActor in onStatusChange(status) }
            },
            log: log
        )

        var responsePath = "none"
        if let endpointSettings = settings.endpoint {
            self.endpointSettings = endpointSettings
            let handler: WatchEndpoint.Handler = { command in await engine.press(command, source: "endpoint") }
            openEndpoint(endpointSettings, handler: handler)
            // Tailscale can connect later, and a port can free up or a network
            // change can drop the listener, so keep trying while it is down.
            tasks.append(Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.endpointRetryInterval)
                    guard !Task.isCancelled, let self else { return }
                    if !self.endpoint.withLock({ $0?.isListening ?? false }) {
                        self.openEndpoint(endpointSettings, handler: handler)
                    }
                }
            })
            responsePath = "endpoint(\(endpointSettings.binding.rawValue):\(endpointSettings.port))"
        } else if let replyTopic = settings.ntfyReplyTopic {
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

    /// Replaces the listener. Fails closed: with the chosen interface down
    /// there is no endpoint, not a wider one.
    private func openEndpoint(_ settings: WatchSettings.Endpoint, handler: @escaping WatchEndpoint.Handler) {
        endpoint.withLock { endpoint in
            endpoint?.stop()
            endpoint = nil
        }
        guard let address = settings.binding.address() else {
            noteEndpointProblem(
                settings.binding == .tailscale ? "Waiting for Tailscale on this Mac" : "No local address",
                detail: "no \(settings.binding.rawValue) address"
            )
            return
        }
        do {
            let opened = try WatchEndpoint(address: address, port: settings.port, token: settings.token)
            opened.start(handler: handler) { [weak self] failure in
                Task { @MainActor [weak self] in
                    self?.noteEndpointProblem("Port \(settings.port) is not available", detail: failure)
                }
            } onListening: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.endpointProblem != nil else { return }
                    self.endpointProblem = nil
                    self.diagnostics.log("Watch", "Endpoint is listening again")
                }
            }
            endpoint.withLock { $0 = opened }
        } catch {
            noteEndpointProblem(
                "Port \(settings.port) is not available",
                detail: DiagnosticsLogFormat.describe(error)
            )
        }
    }

    /// Logs a problem once, however often the retry meets it again.
    private func noteEndpointProblem(_ problem: String, detail: String) {
        guard problem != endpointProblem else { return }
        endpointProblem = problem
        diagnostics.log("Watch", "Endpoint is not listening: \(detail)")
    }
}

/// What Settings shows about the local endpoint.
nonisolated enum WatchEndpointStatus: Equatable, Sendable {
    case listening(address: String, port: UInt16)
    case notListening(reason: String)

    var displayText: String {
        switch self {
        case .listening(let address, let port): "Listening on \(address):\(port)"
        case .notListening(let reason): reason
        }
    }
}
