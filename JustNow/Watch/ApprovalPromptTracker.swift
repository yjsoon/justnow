//
//  ApprovalPromptTracker.swift
//  JustNow
//

import CoreGraphics
import Foundation

/// Turns successive window-list polls into prompts, each reported exactly once.
/// A prompt is its window: it starts when the window appears and ends when the
/// window closes, however many polls see it in between.
nonisolated struct ApprovalPromptTracker {
    /// A dialog's buttons can arrive after its window. Wait this many polls for
    /// them before reporting the prompt as unreadable.
    static let readAttemptsBeforeGivingUp = 3

    private var prompts: [CGWindowID: ApprovalPrompt] = [:]
    private var readAttempts: [CGWindowID: Int] = [:]

    func prompt(withID id: String) -> ApprovalPrompt? {
        prompts.values.first { $0.id == id }
    }

    /// Stops tracking a prompt that was answered, so a repeated tap finds nothing.
    mutating func forget(promptID: String) {
        prompts = prompts.filter { $0.value.id != promptID }
    }

    /// Returns the prompts that are new in this poll.
    mutating func update(
        windows: [ApprovalPromptWindow],
        read: (ApprovalPromptWindow) -> ApprovalPromptContent?,
        makeID: () -> String = ApprovalPromptTracker.randomID
    ) -> [ApprovalPrompt] {
        let visible = Set(windows.map(\.windowID))
        prompts = prompts.filter { visible.contains($0.key) }
        readAttempts = readAttempts.filter { visible.contains($0.key) }

        var newPrompts: [ApprovalPrompt] = []
        for window in windows {
            if let known = prompts[window.windowID] {
                // Keep the window current: a dialog can move while it waits.
                prompts[window.windowID] = ApprovalPrompt(id: known.id, window: window, content: known.content)
                continue
            }
            let content = read(window)
            let attempts = readAttempts[window.windowID, default: 0] + 1
            readAttempts[window.windowID] = attempts
            let isReadable = content.map { !$0.buttons.isEmpty } ?? false
            guard isReadable || attempts >= Self.readAttemptsBeforeGivingUp else { continue }

            let prompt = ApprovalPrompt(id: makeID(), window: window, content: isReadable ? content : nil)
            prompts[window.windowID] = prompt
            newPrompts.append(prompt)
        }
        return newPrompts
    }

    static func randomID() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }
}
