//
//  ApprovalPrompt.swift
//  JustNow
//

import CoreGraphics
import Foundation

/// A window from the system window list that belongs to an approval process.
nonisolated struct ApprovalPromptWindow: Equatable, Sendable {
    let windowID: CGWindowID
    let processID: pid_t
    let processName: String
    /// Global display coordinates, origin at the top left of the main display.
    /// Includes the window's shadow, so it is larger than the dialog itself.
    let bounds: CGRect
}

/// What pressing a button means for the request the prompt makes.
nonisolated enum ApprovalButtonRole: String, Sendable {
    case allow
    case deny
    /// Anything else, such as Help or Open System Settings. Never pressed remotely.
    case other

    /// Classifies a button by its title alone; system prompts use a small vocabulary.
    static func classify(title: String) -> ApprovalButtonRole {
        let normalized = title
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        // Check refusals first: "Don't Allow" also contains "allow".
        if normalized.hasPrefix("don't") || normalized.hasPrefix("do not")
            || denyTitles.contains(normalized) {
            return .deny
        }
        if normalized.hasPrefix("allow") || normalized.hasPrefix("always allow")
            || allowTitles.contains(normalized) {
            return .allow
        }
        return .other
    }

    private static let allowTitles: Set<String> = [
        "ok", "open", "continue", "yes", "accept", "approve", "trust", "connect",
    ]
    private static let denyTitles: Set<String> = [
        "deny", "cancel", "no", "not now", "decline", "never", "block",
    ]
}

nonisolated struct ApprovalPromptButton: Equatable, Sendable {
    let title: String
    let role: ApprovalButtonRole
    /// Global display coordinates, origin at the top left of the main display.
    let frame: CGRect
    let isEnabled: Bool
}

/// What the Accessibility API says a prompt window contains.
nonisolated struct ApprovalPromptContent: Equatable, Sendable {
    /// The dialog's own frame, without the shadow the window list includes.
    let frame: CGRect
    /// Static text in reading order; the first line is the question.
    let texts: [String]
    let buttons: [ApprovalPromptButton]
    /// The dialog has a password field, so only a person at the Mac can approve it.
    let asksForPassword: Bool
}

/// One on-screen approval prompt. It lives as long as its window does.
nonisolated struct ApprovalPrompt: Sendable {
    /// Random, so a remote caller cannot guess the ID of a prompt it was not told about.
    let id: String
    let window: ApprovalPromptWindow
    /// Nil when the dialog could not be read through the Accessibility API.
    let content: ApprovalPromptContent?

    var question: String {
        content?.texts.first ?? "\(window.processName) is asking for approval"
    }

    var detail: String {
        (content?.texts.dropFirst() ?? []).joined(separator: "\n")
    }

    /// Why this prompt cannot be approved remotely, known before anyone tries.
    var needsInPersonReason: String? {
        guard let content else {
            return "JustNow could not read this prompt."
        }
        if content.asksForPassword {
            return "It asks for a password, which JustNow never types."
        }
        if !content.buttons.contains(where: { $0.role == .allow }) {
            return "It has no button JustNow recognises as approval."
        }
        return nil
    }

    /// Buttons a remote caller may press, by their index in `content.buttons`.
    /// Approval is withheld from a prompt that needs a password: pressing its
    /// default button would submit an empty password.
    var remotelyPressableButtons: [(index: Int, button: ApprovalPromptButton)] {
        guard let content else { return [] }
        return content.buttons.enumerated().compactMap { index, button in
            switch button.role {
            case .deny: return (index, button)
            case .allow: return content.asksForPassword ? nil : (index, button)
            case .other: return nil
            }
        }
    }
}
