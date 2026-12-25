//
//  ModeChooserWindowController.swift
//  JustNow
//

import AppKit
import SwiftUI

/// Shows the first-launch mode choice. Choosing saves the mode and reports it;
/// closing the window without choosing reports a cancel, and the next launch
/// asks again.
@MainActor
final class ModeChooserWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var onCancel: (() -> Void)?

    var isVisible: Bool { window != nil }

    func show(onChoice: @escaping (AppMode) -> Void, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        let content = NSHostingController(
            rootView: ModeChooserView { [weak self] mode in
                mode.store()
                self?.onCancel = nil
                self?.window?.close()
                onChoice(mode)
            }
        )
        let window = NSWindow(contentViewController: content)
        window.styleMask = [.titled, .closable]
        window.title = "Welcome to JustNow"
        window.isReleasedWhenClosed = false
        window.delegate = self
        // Size to the SwiftUI content first, or centring uses an empty window.
        window.setContentSize(content.view.fittingSize)
        window.center()
        self.window = window
        bringToFront()
    }

    func bringToFront() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        onCancel?()
        onCancel = nil
    }
}
