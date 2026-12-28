import Foundation

/// A byte-level test that rejects most rows that cannot contain a token
/// under `range(of: token, options: .caseInsensitive)`. That search compares
/// one Character at a time, at about 60 ns per character, which made every
/// non-ASCII search scan all OCR text at about 100 µs per frame. This test
/// costs about a nanosecond per byte. Rows it lets through still go to
/// Foundation, so it can only skip work, never change a result.
///
/// It relies on how swift-foundation's search loop
/// (`_range(of:toHalfWidth:diacriticsInsensitive:caseFold:anchored:backwards:)`
/// in `String+Comparison.swift`, before and after its October 2026 fix for
/// expanding folds) consumes the token:
/// - The loop reaches every token Character and accepts it only when it
///   canonically equals, as itself or as the first Character of its case
///   fold, a Character of the text or of a text Character's case fold. A
///   matching row therefore contains a scalar whose case variants, or their
///   canonical decompositions, include that Character's anchor scalar.
/// - A "simple" token Character (one scalar that neither decomposes nor
///   changes length under case mapping) can only equal a single-scalar
///   Character, so consecutive simple Characters match consecutive text
///   scalars. The exception is a text scalar whose case fold expands into
///   several Characters; a row with such a scalar goes to Foundation.
///
/// Case folding is bounded from above by the closure of the lowercase,
/// uppercase and titlecase mappings, which contains every full case fold.
nonisolated final class UnicodeContainsPrefilter {
    private static let maxPositions = 62
    private static let resolvedBit: UInt64 = 1 << 63
    private static let undecidableBit: UInt64 = 1 << 62

    /// Bit `k` set: this scalar can stand for token Character `k`.
    private let anchorPositions: [Unicode.Scalar: UInt64]
    /// Each run of simple positions, and each other position on its own,
    /// starts and ends at these bits.
    private let runStarts: UInt64
    private let runEnds: UInt64
    /// Lazily filled masks for the Basic Multilingual Plane, indexed by
    /// scalar value (0 = not yet computed). Raw memory keeps the per-byte
    /// loop free of array and exclusivity checks.
    private let bmpMasks = UnsafeMutablePointer<UInt64>.allocate(capacity: 0x1_0000)
    private var astralMasks: [UInt32: UInt64] = [:]

    let token: String

    init(token: String) {
        self.token = token
        var anchorPositions: [Unicode.Scalar: UInt64] = [:]
        var simple: [Bool] = []
        for character in token.prefix(Self.maxPositions) {
            let bit: UInt64 = 1 << UInt64(simple.count)
            let scalars = character.unicodeScalars
            let variants = Self.caseVariants(of: scalars.first!)
            let isSimple = scalars.count == 1 && variants.allSatisfy {
                $0.unicodeScalars.count == 1 && Self.isCanonicallySingle($0.unicodeScalars.first!)
            }
            // A simple Character matches only one of its variants. Any other
            // Character's match canonically contains, for itself or for its
            // case fold's first Character, the decomposition of the first
            // scalar of a variant of its first scalar; one scalar of that
            // decomposition is enough, and a non-ASCII one is rarer.
            for variant in variants {
                let first = variant.unicodeScalars.first!
                anchorPositions[isSimple ? first : Self.anchor(in: first), default: 0] |= bit
            }
            simple.append(isSimple)
        }
        var runStarts: UInt64 = 0
        var runEnds: UInt64 = 0
        for k in simple.indices {
            if k == 0 || !simple[k] || !simple[k - 1] { runStarts |= 1 << UInt64(k) }
            if k == simple.count - 1 || !simple[k] || !simple[k + 1] { runEnds |= 1 << UInt64(k) }
        }
        self.anchorPositions = anchorPositions
        self.runStarts = runStarts
        self.runEnds = runEnds
        bmpMasks.initialize(repeating: 0, count: 0x1_0000)
        for value in 0..<128 {
            bmpMasks[value] = mask(for: Unicode.Scalar(UInt8(value)))
        }
    }

    deinit {
        bmpMasks.deallocate()
    }

    /// False only when `String(cString: text)` cannot contain the token.
    func mayMatch(_ text: UnsafePointer<UInt8>) -> Bool {
        let runStarts = runStarts
        let runEnds = runEnds
        let bmpMasks = bmpMasks
        guard runEnds != 0 else { return true }
        var state: UInt64 = 0
        var found: UInt64 = 0
        var index = 0
        while true {
            let lead = text[index]
            let positions: UInt64
            if lead < 0x80 {
                if lead == 0 { return false }
                positions = bmpMasks[Int(lead)]
                index += 1
            } else {
                guard let (scalar, length) = Self.decode(text + index, lead: lead) else {
                    return true // Invalid UTF-8 is repaired by String(cString:); let Foundation decide.
                }
                positions = mask(forNonASCII: scalar)
                index += length
            }
            if positions & Self.undecidableBit != 0 { return true }
            state = ((state << 1) | runStarts) & positions
            found |= state & runEnds
            if found == runEnds { return true }
        }
    }

    private func mask(forNonASCII value: UInt32) -> UInt64 {
        if value < 0x1_0000 {
            let cached = bmpMasks[Int(value)]
            if cached != 0 { return cached }
            let computed = mask(for: Unicode.Scalar(value)!)
            bmpMasks[Int(value)] = computed
            return computed
        }
        if let cached = astralMasks[value] { return cached }
        let computed = mask(for: Unicode.Scalar(value)!)
        astralMasks[value] = computed
        return computed
    }

    private func mask(for scalar: Unicode.Scalar) -> UInt64 {
        var positions: UInt64 = 0
        var expands = false
        for variant in Self.caseVariants(of: scalar) {
            expands = expands || variant.unicodeScalars.count > 1
            for mapped in variant.unicodeScalars {
                positions |= anchorPositions[mapped] ?? 0
                for decomposed in String(mapped).decomposedStringWithCanonicalMapping.unicodeScalars {
                    positions |= anchorPositions[decomposed] ?? 0
                }
            }
        }
        if expands && positions != 0 { positions |= Self.undecidableBit }
        return positions | Self.resolvedBit
    }

    /// The scalar and every string reachable from it by lowercase, uppercase
    /// and titlecase mappings, applied scalar by scalar.
    private static func caseVariants(of scalar: Unicode.Scalar) -> [String] {
        var seen: Set<String> = [String(scalar)]
        var pending = [String(scalar)]
        while let string = pending.popLast() {
            for mapping in [\Unicode.Scalar.Properties.lowercaseMapping, \.uppercaseMapping, \.titlecaseMapping] {
                let mapped = string.unicodeScalars.map { $0.properties[keyPath: mapping] }.joined()
                if seen.insert(mapped).inserted { pending.append(mapped) }
            }
        }
        return Array(seen)
    }

    private static func isCanonicallySingle(_ scalar: Unicode.Scalar) -> Bool {
        String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars.elementsEqual([scalar])
    }

    private static func anchor(in scalar: Unicode.Scalar) -> Unicode.Scalar {
        let decomposed = String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars
        return decomposed.first { !$0.isASCII } ?? decomposed.first ?? scalar
    }

    /// Strict UTF-8 decoding of one non-ASCII scalar; nil for anything that
    /// is not well-formed, including a terminating NUL inside a sequence.
    private static func decode(_ bytes: UnsafePointer<UInt8>, lead: UInt8) -> (UInt32, Int)? {
        func continuation(_ offset: Int) -> UInt32? {
            let byte = bytes[offset]
            return byte & 0xC0 == 0x80 ? UInt32(byte & 0x3F) : nil
        }
        switch lead {
        case 0xC2...0xDF:
            guard let b1 = continuation(1) else { return nil }
            return (UInt32(lead & 0x1F) << 6 | b1, 2)
        case 0xE0...0xEF:
            guard let b1 = continuation(1), let b2 = continuation(2) else { return nil }
            let value = UInt32(lead & 0x0F) << 12 | b1 << 6 | b2
            guard value >= 0x800, !(0xD800...0xDFFF).contains(value) else { return nil }
            return (value, 3)
        case 0xF0...0xF4:
            guard let b1 = continuation(1), let b2 = continuation(2), let b3 = continuation(3) else { return nil }
            let value = UInt32(lead & 0x07) << 18 | b1 << 12 | b2 << 6 | b3
            guard (0x1_0000...0x10_FFFF).contains(value) else { return nil }
            return (value, 4)
        default:
            return nil
        }
    }
}
