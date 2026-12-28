//
//  PerceptualHash.swift
//  JustNow
//

import CoreGraphics

nonisolated struct PerceptualHash {
    private static let side = 8
    private static let fallbackColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    /// BGRX, one byte per channel.
    private static let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue
        | CGBitmapInfo.byteOrder32Little.rawValue

    /// Compute a 64-bit perceptual hash from a CGImage
    /// Uses average hash algorithm: resize to 8x8, convert to grayscale, threshold by mean
    /// Runs on background thread to keep main actor responsive
    @concurrent
    @Sendable
    static func compute(from cgImage: CGImage) async -> UInt64 {
        guard !Task.isCancelled else { return 0 }

        // Downsample in the image's own RGB colour space and take luma from
        // the 64 result pixels. Drawing into any other colour space (such as
        // DeviceGray) makes CoreGraphics colour-convert every source pixel
        // before it downsamples, which costs ~10-35 ms per screen capture.
        let pixelCount = side * side
        var luma = [UInt8](repeating: 0, count: pixelCount)
        let drew = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: pixelCount * 4) { buffer in
            buffer.initialize(repeating: 0)
            let sourceSpace = cgImage.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            guard let context = makeContext(buffer, space: sourceSpace ?? fallbackColorSpace)
                ?? makeContext(buffer, space: fallbackColorSpace) else {
                return false
            }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))

            for index in 0..<pixelCount {
                let blue = UInt32(buffer[index * 4])
                let green = UInt32(buffer[index * 4 + 1])
                let red = UInt32(buffer[index * 4 + 2])
                // Rec. 709 weights scaled to sum to 256, so grey stays exact.
                luma[index] = UInt8((54 * red + 183 * green + 19 * blue) >> 8)
            }
            return true
        }
        guard drew else { return 0 }

        // Calculate mean
        let sum = luma.reduce(0) { $0 + Int($1) }
        let mean = UInt8(sum / pixelCount)

        guard !Task.isCancelled else { return 0 }

        // Build hash: 1 if pixel > mean, else 0
        var hash: UInt64 = 0
        for (index, pixel) in luma.enumerated() {
            if pixel > mean {
                hash |= (1 << index)
            }
        }

        // Uniform frames set no bits, but 0 is the "no hash" legacy sentinel
        // that dedupe and timeline filtering treat as always-keep. Synthesise
        // a brightness-bucketed fallback instead: 1..16 low bits depending on
        // mean (black = 0x1, white = 0xFFFF), so identical solids still share
        // a hash and dedupe, while solids differ by one bit per bucket of
        // brightness separation (black vs white: 15), so visually distinct
        // solids clear every hamming threshold in use.
        if hash == 0 {
            let bits = UInt64(mean / 16) + 1
            hash = (1 << bits) - 1
        }

        return hash
    }

    private static func makeContext(
        _ buffer: UnsafeMutableBufferPointer<UInt8>,
        space: CGColorSpace
    ) -> CGContext? {
        CGContext(
            data: buffer.baseAddress,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: space,
            bitmapInfo: bitmapInfo
        )
    }

    /// Calculate Hamming distance between two hashes
    static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int {
        let xor = a ^ b
        return xor.nonzeroBitCount
    }
}
