//
//  FramePreviewImage.swift
//  JustNow
//

import CoreGraphics
import Foundation

/// A frame decoded off the main thread at the pixel size the overlay draws
/// it, so the main thread only copies pixels. Full-resolution consumers (text
/// grab, screenshot crops, OCR, clipboard export) load the source image instead.
nonisolated final class FramePreviewImage: Sendable {
    let image: CGImage
    /// The bounds this preview was rendered for; another size needs a new render.
    let fittingPixelSize: CGSize

    init(source: CGImage, fittingPixelSize: CGSize) {
        // Concurrency threads do not drain autorelease pools between jobs, so
        // drain the decode's temporaries here. If a bitmap cannot be made, the
        // lazily decoded source still draws.
        self.image = autoreleasepool {
            ImageEncoder.decodedImage(from: source, fittingPixelSize: fittingPixelSize)
        } ?? source
        self.fittingPixelSize = fittingPixelSize
    }

    var byteCost: Int {
        max(image.bytesPerRow * image.height, image.width * image.height * 4)
    }
}

/// Bounds how many preview renders run at once. A cancelled waiter leaves the
/// queue without rendering, so scrubbing past frames does not pile up decodes.
actor PreviewRenderLimiter {
    private let limit: Int
    private var running = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(limit: Int) {
        self.limit = limit
    }

    /// Waits for a slot. Every successful return must be paired with `release()`.
    func acquire() async throws {
        try Task.checkCancellation()
        if running < limit {
            running += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    func release() {
        if waiters.isEmpty {
            running -= 1
        } else {
            // Hand the slot straight to the next waiter.
            waiters.removeFirst().continuation.resume()
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
