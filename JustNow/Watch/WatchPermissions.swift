//
//  WatchPermissions.swift
//  JustNow
//

import AppKit
import ApplicationServices
import CoreGraphics

/// What the menu bar reports about Watch.
nonisolated enum WatchStatus: Equatable, Sendable {
    case active
    /// Without Accessibility, prompts cannot be read or answered.
    case needsAccessibility

    var displayText: String {
        switch self {
        case .active: "Active"
        case .needsAccessibility: "Needs Accessibility"
        }
    }

    static var current: WatchStatus {
        AXIsProcessTrusted() ? .active : .needsAccessibility
    }
}

/// Asks for what Watch needs through macOS's own prompts: once each, and one
/// at a time. After that the menu bar item leads to System Settings.
@MainActor
enum WatchPermissions {
    static let didRequestAccessibilityKey = "didRequestAccessibilityAccess"
    static let didRequestScreenRecordingKey = "didRequestNativeScreenRecordingAccess"

    /// - Parameters:
    ///   - rewindIsRunning: Rewind's launch flow owns the Screen Recording
    ///     request, so Watch leaves that permission to it.
    ///   - wantsScreenshots: Whether alerts include a picture of the prompt,
    ///     the only thing Watch needs Screen Recording for.
    static func requestIfNeeded(
        rewindIsRunning: Bool,
        wantsScreenshots: Bool,
        defaults: UserDefaults = .standard
    ) async {
        let hasScreenRecording = CGPreflightScreenCaptureAccess()
        // Rewind is asking for Screen Recording this launch, and that ends in
        // a relaunch. Ask for Accessibility after it.
        if rewindIsRunning, !hasScreenRecording { return }

        if !AXIsProcessTrusted(), !defaults.bool(forKey: didRequestAccessibilityKey) {
            defaults.set(true, forKey: didRequestAccessibilityKey)
            DiagnosticsLog.shared.log("Permission", "Requesting Accessibility through the native prompt")
            // The key is kAXTrustedCheckOptionPrompt, an unsafe global in Swift.
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            await NativePermissionPrompt.waitUntilDismissed()
        }

        guard !rewindIsRunning, wantsScreenshots, !hasScreenRecording, !Task.isCancelled,
              !defaults.bool(forKey: didRequestScreenRecordingKey) else { return }
        defaults.set(true, forKey: didRequestScreenRecordingKey)
        DiagnosticsLog.shared.log("Permission", "Requesting Screen Recording through the native prompt")
        _ = CGRequestScreenCaptureAccess()
        // Watch starts after this, so it does not report JustNow's own prompt.
        await NativePermissionPrompt.waitUntilDismissed()
    }

    /// What to add to the explanation of Accessibility, for a macOS whose
    /// System Settings lists that permission under another name.
    static var accessibilitySettingsNote: String? {
        if #available(macOS 27, *) {
            "System Settings lists this permission as System & App Protection Override."
        } else {
            nil
        }
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// macOS's Screen Recording and Accessibility prompts, which run in their own
/// `universalAccessAuthWarn` process. Window owners are readable without
/// Screen Recording permission.
@MainActor
enum NativePermissionPrompt {
    static func isOnScreen() -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { $0[kCGWindowOwnerName as String] as? String == "universalAccessAuthWarn" }
    }

    /// Whether the prompt shows up within two seconds. macOS shows nothing
    /// when it already holds an answer.
    static func appeared() async -> Bool {
        for _ in 0..<10 {
            if isOnScreen() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    static func waitUntilDismissed() async {
        guard await appeared() else { return }
        while isOnScreen(), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
        }
    }
}
