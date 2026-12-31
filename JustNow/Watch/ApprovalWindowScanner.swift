//
//  ApprovalWindowScanner.swift
//  JustNow
//

import CoreGraphics
import Foundation

/// Finds approval prompts in the system window list. This is the cheap first
/// tier of detection: it reads window metadata only, never pixels, and needs
/// no permission because it does not use window titles.
nonisolated enum ApprovalWindowScanner {
    /// Processes that put up system approval prompts.
    static let defaultProcessNames: [String] = [
        "UserNotificationCenter",   // Privacy (TCC) prompts and generic system alerts.
        "SecurityAgent",            // Administrator and keychain passwords.
        "CoreServicesUIAgent",      // Gatekeeper and "downloaded from the internet".
        "universalAccessAuthWarn",  // Accessibility access.
        "CoreLocationAgent",        // Location access.
        "coreautha",                // Touch ID and password sheets.
    ]

    /// What Settings calls the prompts a process puts up, and what answering
    /// them remotely can do. A process added by hand goes by its own name.
    static func promptKind(ofProcess name: String) -> (title: String, detail: String?) {
        switch name {
        case "UserNotificationCenter":
            ("Privacy requests", "Camera, microphone, contacts, automation and similar.")
        case "SecurityAgent":
            ("Password requests", "Refusing only. JustNow never types a password.")
        case "CoreServicesUIAgent":
            ("Warnings about opening apps", "Downloaded or unidentified apps.")
        case "universalAccessAuthWarn":
            ("Screen Recording and Accessibility requests", "Deny only. Allowing happens in System Settings.")
        case "CoreLocationAgent":
            ("Location requests", nil)
        case "coreautha":
            ("Touch ID requests", nil)
        default:
            (name, nil)
        }
    }

    /// Smaller windows are helper surfaces, not dialogs.
    static let minimumSize = CGSize(width: 150, height: 80)

    static func scan(processNames: Set<String>) -> [ApprovalPromptWindow] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return promptWindows(in: list, processNames: processNames)
    }

    static func promptWindows(
        in windowList: [[String: Any]],
        processNames: Set<String>
    ) -> [ApprovalPromptWindow] {
        windowList.compactMap { info in
            guard let processName = info[kCGWindowOwnerName as String] as? String,
                  processNames.contains(processName),
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let processID = info[kCGWindowOwnerPID as String] as? pid_t,
                  let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                  bounds.width >= minimumSize.width,
                  bounds.height >= minimumSize.height,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0
            else { return nil }
            return ApprovalPromptWindow(
                windowID: windowID,
                processID: processID,
                processName: processName,
                bounds: bounds
            )
        }
    }

    static func isOnScreen(_ window: ApprovalPromptWindow) -> Bool {
        let options: CGWindowListOption = [.optionOnScreenOnly, .optionIncludingWindow]
        guard let list = CGWindowListCopyWindowInfo(options, window.windowID) as? [[String: Any]] else {
            return false
        }
        return list.contains { ($0[kCGWindowNumber as String] as? CGWindowID) == window.windowID }
    }
}
