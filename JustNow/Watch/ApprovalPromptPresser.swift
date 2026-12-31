//
//  ApprovalPromptPresser.swift
//  JustNow
//

import CoreGraphics
import Foundation

nonisolated enum ApprovalPressMethod: String, Sendable, CaseIterable {
    /// `AXPress` on the button: exact, and leaves the pointer alone.
    case accessibility
    /// A synthetic click at the button's centre, for buttons that ignore `AXPress`.
    case simulatedClick
}

nonisolated enum ApprovalPressOutcome: Equatable, Sendable {
    /// The prompt went away after the press.
    case pressed(ApprovalPressMethod)
    /// macOS did not act on anything JustNow can send; a person has to answer.
    case needsInPerson(reason: String)
}

/// Presses a prompt's button and confirms the result by watching the prompt
/// disappear, because macOS reports success for input it then ignores.
nonisolated enum ApprovalPromptPresser {
    static func press(
        _ button: ApprovalPromptButton,
        in prompt: ApprovalPrompt,
        methods: [ApprovalPressMethod] = ApprovalPressMethod.allCases,
        settleTimeout: TimeInterval = 2
    ) async -> ApprovalPressOutcome {
        // A password prompt's approve button submits the password field. Never drive it.
        if button.role == .allow, let reason = prompt.needsInPersonReason {
            return .needsInPerson(reason: reason)
        }
        for method in methods {
            switch method {
            case .accessibility:
                guard AccessibilityDialogReader.press(buttonTitled: button.title, in: prompt.window) else {
                    continue
                }
            case .simulatedClick:
                // Aim only at where the button is now. If it cannot be found again,
                // a click would land on whatever replaced the dialog.
                guard let frame = AccessibilityDialogReader.read(prompt.window)?
                    .buttons.first(where: { $0.title == button.title })?.frame else {
                    continue
                }
                click(at: CGPoint(x: frame.midX, y: frame.midY))
            }
            if await promptClosed(prompt, within: settleTimeout) {
                return .pressed(method)
            }
        }
        return .needsInPerson(reason: "macOS did not accept a remote press on this prompt.")
    }

    private static func promptClosed(_ prompt: ApprovalPrompt, within timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !ApprovalWindowScanner.isOnScreen(prompt.window) { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return !ApprovalWindowScanner.isOnScreen(prompt.window)
    }

    private static func click(at point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        let original = CGEvent(source: nil)?.location
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
            usleep(40_000)
        }
        // Put the pointer back so a person at the Mac is not left hunting for it.
        if let original {
            CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: original, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
    }
}
