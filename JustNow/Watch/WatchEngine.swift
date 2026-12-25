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
    /// Writes one line to the diagnostics log. Lines never contain prompt text.
    private let log: @Sendable (String) -> Void
    private var tracker = ApprovalPromptTracker()
    private var pressesInFlight: Set<String> = []

    init(
        settings: WatchSettings,
        channels: [any WatchAlertChannel],
        auditLog: WatchAuditLog,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.settings = settings
        self.channels = channels
        self.auditLog = auditLog
        self.log = log
    }

    /// Polls until the task is cancelled.
    func run() async {
        if !AXIsProcessTrusted() {
            log("Accessibility is not granted; prompts will be reported without text or buttons")
        }
        let processNames = Set(settings.processNames)
        while !Task.isCancelled {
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

    private func announce(_ prompt: ApprovalPrompt) async {
        // Prompt text is the user's business; diagnostics record only the shape.
        log(
            "Prompt detected process=\(prompt.window.processName) read=\(prompt.content != nil) buttons=\(prompt.content?.buttons.count ?? 0)"
        )
        let actions = actions(for: prompt)
        var lines = [prompt.detail, "From \(prompt.window.processName)."]
        if let reason = prompt.needsInPersonReason {
            lines.append("Needs you in person. \(reason)")
        } else if actions.isEmpty {
            lines.append("Remote presses are off for \(prompt.window.processName).")
        }
        let image = settings.includesScreenshot ? await WatchPromptScreenshot.capturePNG(of: prompt) : nil
        await send(WatchAlert(
            title: prompt.question,
            message: lines.filter { !$0.isEmpty }.joined(separator: "\n"),
            imagePNG: image,
            actions: actions
        ))
    }

    /// One alert button per button a remote caller may press, routed to the
    /// endpoint when it is on and to the reply topic otherwise.
    private func actions(for prompt: ApprovalPrompt) -> [WatchAlertAction] {
        guard settings.remotePressProcessNames.contains(prompt.window.processName) else { return [] }
        return prompt.remotelyPressableButtons.compactMap { index, button in
            let command = WatchPressCommand(promptID: prompt.id, buttonIndex: index)
            if let endpoint = settings.endpoint {
                return WatchAlertAction(
                    label: button.title,
                    url: endpoint.publicURL.appendingPathComponent(command.endpointPath),
                    headers: ["Authorization": "Bearer \(endpoint.token)"],
                    body: nil
                )
            }
            if let replyTopic = settings.ntfyReplyTopic {
                return WatchAlertAction(
                    label: button.title,
                    url: settings.ntfyServer.appendingPathComponent(replyTopic),
                    headers: [:],
                    body: command.replyBody
                )
            }
            return nil
        }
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
