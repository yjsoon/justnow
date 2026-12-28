//
//  CapturePixels.swift
//  JustNow
//

import CoreGraphics
import Foundation

nonisolated enum CapturePixels {
    /// True only when both captures have the same layout and every visible
    /// byte matches. Off the main actor: about 1 ms for a 5K frame, and a
    /// changed frame stops at its first differing row.
    @concurrent
    static func areIdentical(_ lhs: CGImage, _ rhs: CGImage) async -> Bool {
        guard !Task.isCancelled else { return false }
        let height = lhs.height
        let rowBytes = (lhs.width * lhs.bitsPerPixel + 7) / 8
        guard lhs.width > 0, height > 0,
              lhs.width == rhs.width, height == rhs.height,
              lhs.bitsPerComponent == rhs.bitsPerComponent,
              lhs.bitsPerPixel == rhs.bitsPerPixel,
              lhs.bitmapInfo == rhs.bitmapInfo,
              lhs.colorSpace == rhs.colorSpace,
              rowBytes <= lhs.bytesPerRow, rowBytes <= rhs.bytesPerRow,
              let lhsData = lhs.dataProvider?.data, let rhsData = rhs.dataProvider?.data,
              let lhsBytes = CFDataGetBytePtr(lhsData), let rhsBytes = CFDataGetBytePtr(rhsData),
              CFDataGetLength(lhsData) >= (height - 1) * lhs.bytesPerRow + rowBytes,
              CFDataGetLength(rhsData) >= (height - 1) * rhs.bytesPerRow + rowBytes,
              // Two captures backed by the same memory prove nothing.
              lhsBytes != rhsBytes else {
            return false
        }
        // `CFDataGetBytePtr` does not keep the copied provider data alive.
        return withExtendedLifetime((lhsData, rhsData)) {
            for row in 0..<height
            where memcmp(lhsBytes + row * lhs.bytesPerRow, rhsBytes + row * rhs.bytesPerRow, rowBytes) != 0 {
                return false
            }
            return true
        }
    }
}
