//
//  WatchEngine.swift
//  JustNow
//

import ApplicationServices
import Foundation

/// Watch mode's loop: poll the window list, read new approval prompts through
/// the Accessibility API, alert once per prompt, and press a button when a
/// remote caller asks. It never touches the rewind capture loop.
actor WatchEngine {
    private static let pollInterval: UInt64 = 1_000_000_000

    private let settings: WatchSettings
    private let channels: [any WatchAlertChannel]
    private let auditLog: WatchAuditLog
    /// Whether the local endpoint is accepting connections at this moment.
    private let endpointIsListening: @Sendable () -> Bool
    private let onStatusChange: @Sendable (WatchStatus) -> Void
    /// Writes one line to the diagnostics log. Lines never contain prompt text.
    private let log: @Sendable (String) -> Void
    private var lastStatus: WatchStatus?
    private var tracker = ApprovalPromptTracker()
    private var pressesInFlight: Set<String> = []

    init(
        settings: WatchSettings,
        channels: [any WatchAlertChannel],
        auditLog: WatchAuditLog,
        endpointIsListening: @escaping @Sendable () -> Bool,
        onStatusChange: @escaping @Sendable (WatchStatus) -> Void = { _ in },
        log: @escaping @Sendable (String) -> Void
    ) {
        self.settings = settings
        self.channels = channels
        self.auditLog = auditLog
        self.endpointIsListening = endpointIsListening
        self.onStatusChange = onStatusChange
        self.log = log
    }

    /// Polls until the task is cancelled.
    func run() async {
        let processNames = Set(settings.processNames)
        while !Task.isCancelled {
            reportStatusIfChanged()
            let windows = ApprovalWindowScanner.scan(processNames: processNames)
            let newPrompts = tracker.update(windows: windows, read: AccessibilityDialogReader.read)
            for prompt in newPrompts {
                await announce(prompt)
            }
            try? await Task.sleep(nanoseconds: Self.pollInterval)
        }
    }

    /// Presses a button for a remote caller, subject to the allowlist, and
    /// records the attempt. `source` names how the request arrived.
    func press(_ command: WatchPressCommand, source: String) async -> WatchPressResult {
        guard let prompt = tracker.prompt(withID: command.promptID),
              !pressesInFlight.contains(prompt.id) else {
            log("Remote press result=unknownPrompt source=\(source)")
            return .unknownPrompt
        }
        pressesInFlight.insert(prompt.id)
        defer { pressesInFlight.remove(prompt.id) }

        let button = prompt.remotelyPressableButtons.first { $0.index == command.buttonIndex }?.button
        let screenshot = await WatchPromptScreenshot.capturePNG(of: prompt)
        var method: ApprovalPressMethod?
        let result: WatchPressResult
        if !settings.remotePressProcessNames.contains(prompt.window.processName) {
            result = .notAllowed(processName: prompt.window.processName)
        } else if let button {
            switch await ApprovalPromptPresser.press(button, in: prompt) {
            case .pressed(let used):
                method = used
                result = .pressed(button: button.title, method: used)
                tracker.forget(promptID: prompt.id)
            case .needsInPerson(let reason):
                result = .needsInPerson(reason: reason)
            }
        } else {
            result = .notPressable
        }

        auditLog.record(
            WatchAuditLog.Entry(
                date: Date(),
                processName: prompt.window.processName,
                question: prompt.question,
                button: button?.title,
                result: result.code,
                method: method?.rawValue,
                source: source
            ),
            screenshotPNG: screenshot
        )
        log(
            "Remote press result=\(result.code) method=\(method?.rawValue ?? "none") process=\(prompt.window.processName) source=\(source)"
        )
        // A reply-topic tap gets no HTTP response, so always say what happened.
        await send(WatchAlert(title: result.summary, message: prompt.question, imagePNG: nil, actions: []))
        return result
    }

    // MARK: - Private

    /// Accessibility can be granted or taken away while Watch runs.
    private func reportStatusIfChanged() {
        let status = WatchStatus.current
        guard status != lastStatus else { return }
        lastStatus = status
        if status == .needsAccessibility {
            log("Accessibility is not granted; prompts will be reported without text or buttons")
        }
        onStatusChange(status)
    }

    private func announce(_ prompt: ApprovalPrompt) async {
        // Prompt text is the user's business; diagnostics record only the shape.
        log(
            "Prompt detected process=\(prompt.window.processName) read=\(prompt.content != nil) buttons=\(prompt.content?.buttons.count ?? 0)"
        )
        let (actions, unavailableReason) = alertActions(for: prompt)
        var lines = [prompt.detail, "From \(prompt.window.processName)."]
        if let reason = prompt.needsInPersonReason {
            lines.append("Needs you in person. \(reason)")
        }
        if let unavailableReason {
            lines.append(unavailableReason)
        }
        let image = settings.includesScreenshot ? await WatchPromptScreenshot.capturePNG(of: prompt) : nil
        await send(WatchAlert(
            title: prompt.question,
            message: lines.filter { !$0.isEmpty }.joined(separator: "\n"),
            imagePNG: image,
            actions: actions
        ))
    }

    /// One alert button per button a remote caller may press, or the reason
    /// the alert has none. A button is offered only while something is
    /// listening for its tap.
    private func alertActions(for prompt: ApprovalPrompt) -> (actions: [WatchAlertAction], unavailableReason: String?) {
        let processName = prompt.window.processName
        guard settings.remotePressProcessNames.contains(processName) else {
            return ([], "Remote presses are off for \(processName).")
        }
        guard let route = settings.responseRoute(endpointIsListening: endpointIsListening()) else {
            let reason = settings.endpoint == nil
                ? "No way to answer remotely is set up."
                : "The endpoint for remote answers is not running."
            return ([], reason)
        }
        let actions = prompt.remotelyPressableButtons.compactMap { index, button in
            route.action(label: button.title, command: WatchPressCommand(promptID: prompt.id, buttonIndex: index))
        }
        return (actions, nil)
    }

    private func send(_ alert: WatchAlert) async {
        for channel in channels {
            do {
                try await channel.send(alert)
            } catch {
                log("Alert failed: \(DiagnosticsLogFormat.describe(error))")
            }
        }
    }
}
