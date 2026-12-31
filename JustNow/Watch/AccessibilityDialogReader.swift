//
//  AccessibilityDialogReader.swift
//  JustNow
//

import ApplicationServices
import Foundation

/// Reads an approval prompt's text and buttons through the Accessibility API,
/// and presses a button by reference. Requires Accessibility permission.
nonisolated enum AccessibilityDialogReader {
    /// A slow or hung prompt owner must not stall the watch loop.
    private static let messagingTimeout: Float = 1.5
    private static let maximumElements = 300
    private static let maximumDepth = 10
    private static let windowControlSubroles: Set<String> = [
        "AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton", "AXToolbarButton",
    ]

    static func read(_ window: ApprovalPromptWindow) -> ApprovalPromptContent? {
        readDialog(window)?.content
    }

    /// Presses the button with `title`, looked up afresh so the reference is
    /// never stale. Returns false when the button is gone, disabled, or the
    /// owner rejected the action.
    static func press(buttonTitled title: String, in window: ApprovalPromptWindow) -> Bool {
        guard let dialog = readDialog(window),
              let index = dialog.content.buttons.firstIndex(where: { $0.title == title }),
              dialog.content.buttons[index].isEnabled
        else { return false }
        return AXUIElementPerformAction(dialog.buttonElements[index], kAXPressAction as CFString) == .success
    }

    // MARK: - Private

    private struct Dialog {
        let content: ApprovalPromptContent
        /// Parallel to `content.buttons`.
        let buttonElements: [AXUIElement]
    }

    private static func readDialog(_ window: ApprovalPromptWindow) -> Dialog? {
        let application = AXUIElementCreateApplication(window.processID)
        AXUIElementSetMessagingTimeout(application, messagingTimeout)
        guard let dialogElement = dialogElement(of: application, for: window),
              let dialogFrame = frame(of: dialogElement)
        else { return nil }

        var texts: [String] = []
        var buttons: [ApprovalPromptButton] = []
        var buttonElements: [AXUIElement] = []
        var asksForPassword = false
        var visited = 0

        func walk(_ element: AXUIElement, depth: Int) {
            guard depth <= maximumDepth, visited < maximumElements else { return }
            visited += 1
            let role = string(element, kAXRoleAttribute)
            let subrole = string(element, kAXSubroleAttribute)
            switch role {
            case kAXStaticTextRole:
                if let value = string(element, kAXValueAttribute)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                    texts.append(value)
                }
            case kAXButtonRole:
                if let title = label(of: element),
                   !windowControlSubroles.contains(subrole ?? ""),
                   let buttonFrame = frame(of: element) {
                    buttons.append(ApprovalPromptButton(
                        title: title,
                        role: .classify(title: title),
                        frame: buttonFrame,
                        isEnabled: bool(element, kAXEnabledAttribute) ?? true
                    ))
                    buttonElements.append(element)
                }
                return
            case kAXTextFieldRole:
                if subrole == kAXSecureTextFieldSubrole { asksForPassword = true }
            default:
                break
            }
            for child in children(of: element) {
                walk(child, depth: depth + 1)
            }
        }
        walk(dialogElement, depth: 0)

        return Dialog(
            content: ApprovalPromptContent(
                frame: dialogFrame,
                texts: texts,
                buttons: buttons,
                asksForPassword: asksForPassword
            ),
            buttonElements: buttonElements
        )
    }

    /// The window list and the Accessibility API identify windows differently,
    /// so match on geometry: the dialog lies inside the listed bounds, which
    /// add the window's shadow.
    private static func dialogElement(
        of application: AXUIElement,
        for window: ApprovalPromptWindow
    ) -> AXUIElement? {
        let candidates = (value(application, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        let matches = candidates.filter { candidate in
            guard let candidateFrame = frame(of: candidate) else { return false }
            return window.bounds.insetBy(dx: -2, dy: -2).contains(candidateFrame)
        }
        if let match = matches.first { return match }

        // Some agents do not list their dialog under AXWindows; ask what is at its centre.
        var hit: AXUIElement?
        let centre = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        guard AXUIElementCopyElementAtPosition(application, Float(centre.x), Float(centre.y), &hit) == .success,
              let hit else { return nil }
        if string(hit, kAXRoleAttribute) == kAXWindowRole { return hit }
        return value(hit, kAXWindowAttribute).map { $0 as! AXUIElement }
    }

    /// AppKit dialogs put a button's label in its title; SwiftUI ones, such as
    /// SecurityAgent's password sheet, put it in the description.
    private static func label(of button: AXUIElement) -> String? {
        [kAXTitleAttribute, kAXDescriptionAttribute].lazy
            .compactMap { string(button, $0) }
            .first { !$0.isEmpty }
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else {
            return nil
        }
        return result
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        value(element, attribute) as? String
    }

    private static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        value(element, attribute) as? Bool
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        (value(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let positionValue = value(element, kAXPositionAttribute),
              let sizeValue = value(element, kAXSizeAttribute),
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
