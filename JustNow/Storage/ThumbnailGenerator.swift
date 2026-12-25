//
//  ThumbnailGenerator.swift
//  JustNow
//

import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

nonisolated enum ImageEncoder {
    static let thumbnailMaxSize: CGFloat = 200
    static let thumbnailQuality: CGFloat = 0.7
    static let fullImageQuality: CGFloat = 0.85
    static let lowPowerFullImageQuality: CGFloat = 0.7

    /// Generate a thumbnail from a CGImage
    static func generateThumbnail(from cgImage: CGImage) -> CGImage? {
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        guard width > 0, height > 0 else { return nil }
        // Never upscale: a source already smaller than the thumbnail cap
        // should be stored as-is rather than inflated to 200pt.
        let scale = min(1, thumbnailMaxSize / max(width, height))

        // Extreme aspect ratios must not truncate a dimension to 0,
        // which would make CGContext creation fail.
        let newWidth = max(1, Int(width * scale))
        let newHeight = max(1, Int(height * scale))

        guard let context = CGContext(
            data: nil,
            width: newWidth,
            height: newHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        return context.makeImage()
    }

    /// Decode `cgImage` into a new bitmap scaled to fit within
    /// `fittingPixelSize`, never upscaled. A lazily decoded JPEG otherwise
    /// decodes and resamples on whichever thread first draws it; drawing this
    /// result at its own pixel size is a plain copy.
    static func decodedImage(from cgImage: CGImage, fittingPixelSize bounds: CGSize) -> CGImage? {
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        guard width > 0, height > 0, bounds.width >= 1, bounds.height >= 1 else { return nil }
        let scale = min(1, bounds.width / width, bounds.height / height)
        // Round to the nearest pixel but never past the bounds, so the view
        // can show the result at exactly its pixel size.
        let newWidth = max(1, min(Int(bounds.width), Int((width * scale).rounded())))
        let newHeight = max(1, min(Int(bounds.height), Int((height * scale).rounded())))
        let colorSpace = cgImage.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()

        guard let context = CGContext(
            data: nil,
            width: newWidth,
            height: newHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        return context.makeImage()
    }

    /// Encode CGImage as JPEG data
    static func jpegData(from cgImage: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)

        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// Decode JPEG data to CGImage.
    static func cgImage(from jpegData: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Overlay preview renders only. ImageIO's hardware JPEG decoder leaves
    /// each decoded frame in a surface that macOS reclaims lazily, so
    /// rendering previews while scrubbing 5K frames held over 1 GB of freed
    /// surfaces. Software decode frees as it goes at about the same speed.
    /// The key is undocumented, so if ImageIO rejects it this falls back to
    /// the default decode; storage, OCR and quarantine keep `cgImage(from:)`.
    static func previewSourceImage(from jpegData: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil) else {
            return nil
        }
        let softwareDecode = ["kCGImageSourceUseHardwareAcceleration" as CFString: false] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, softwareDecode)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
