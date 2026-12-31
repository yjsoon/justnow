//
//  WatchPromptScreenshot.swift
//  JustNow
//

import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Captures just the prompt for an alert or the audit log. This is a one-off
/// capture of a small rectangle, separate from the rewind capture loop.
nonisolated enum WatchPromptScreenshot {
    static func capturePNG(of prompt: ApprovalPrompt) async -> Data? {
        // The dialog's own frame leaves out the shadow, and so whatever is behind it.
        let rect = (prompt.content?.frame ?? prompt.window.bounds).integral
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }) else {
                return nil
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let configuration = SCStreamConfiguration()
            configuration.sourceRect = rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            let scale = CGFloat(filter.pointPixelScale)
            configuration.width = Int(rect.width * scale)
            configuration.height = Int(rect.height * scale)
            configuration.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            return pngData(from: image)
        } catch {
            return nil
        }
    }

    private static func pngData(from image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
