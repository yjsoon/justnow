//
//  SearchTextLayout.swift
//  JustNow
//

import CoreGraphics
import Foundation

nonisolated enum SearchQueryTokeniser {
    static func tokens(from query: String) -> [String] {
        query
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}

nonisolated struct SearchTextLayout: Codable, Sendable {
    let lines: [SearchTextLine]

    // Old accurate-OCR layouts use "lines". Treat them as cache misses so
    // index-matching boxes regenerate lazily without touching indexed text.
    private enum CodingKeys: String, CodingKey {
        case lines = "indexedLines"
    }

    /// Keeps combining marks attached to their base letters, matching FTS5
    /// `unicode61 remove_diacritics 2` instead of splitting words at diacritics.
    private static let tokenSeparators = CharacterSet.alphanumerics
        .union(.nonBaseCharacters)
        .inverted

    private struct QueryToken {
        let raw: String
        let compatibilityFolded: String
        let isNonASCII: Bool
    }

    var isEmpty: Bool {
        lines.isEmpty
    }

    func highlightRects(matching query: String) -> [CGRect] {
        let rawTokens = query
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTokens.isEmpty else {
            guard !trimmedQuery.isEmpty else { return [] }
            // Align with TextCache's punctuation-only SQLite `instr(lower(text), lower(?))`
            // path: match exact lowered Unicode scalars without compatibility folding.
            let loweredQuery = trimmedQuery.lowercased().unicodeScalars
            return lines.compactMap { line in
                Self.containsUnicodeScalars(
                    in: line.text.lowercased().unicodeScalars,
                    needle: loweredQuery
                ) ? line.rect : nil
            }
        }

        let queryTokens = rawTokens.map { token in
            QueryToken(
                raw: token,
                compatibilityFolded: token.decomposedStringWithCompatibilityMapping,
                // Classify before case folding so characters like K (U+212A)
                // stay aligned with TextCache's Unicode fallback path.
                isNonASCII: !token.allSatisfy(\.isASCII)
            )
        }

        var rects: [CGRect] = []
        rects.reserveCapacity(lines.count)

        // Single pass: collect word-level rects when we can, fall back to the
        // line rect when the query matches the line as a whole.
        for line in lines {
            var lineHasWordHit = false
            for word in line.words {
                guard Self.textMatches(word.text, anyOf: queryTokens) else { continue }
                rects.append(word.rect)
                lineHasWordHit = true
            }

            if lineHasWordHit {
                continue
            }

            if Self.textMatches(line.text, anyOf: queryTokens) {
                rects.append(line.rect)
            }
        }

        if !rects.isEmpty {
            return rects
        }

        // Last-resort literal fallback when OCR boxes or FTS5 token boundaries
        // split combining sequences or non-ASCII text differently from Foundation
        // (for example, FTS5 splits `"a\u{0305}bc"` into `"a"` and `"bc"`).
        guard !trimmedQuery.isEmpty else {
            return []
        }

        let queryHasNonASCII = queryTokens.contains(where: \.isNonASCII)
        return lines.compactMap { line in
            guard queryHasNonASCII || !line.text.allSatisfy(\.isASCII) else { return nil }
            return Self.containsLiteralMatch(in: line.text, needle: trimmedQuery) ? line.rect : nil
        }
    }

    private static func textMatches(_ text: String, anyOf queryTokens: [QueryToken]) -> Bool {
        let candidateTokens = text
            .components(separatedBy: tokenSeparators)
            .filter { !$0.isEmpty }

        for query in queryTokens {
            if query.isNonASCII, containsLiteralMatch(in: text, needle: query.raw) {
                return true
            }
            for candidate in candidateTokens {
                if candidate.range(
                    of: query.raw,
                    options: [.anchored, .caseInsensitive, .diacriticInsensitive]
                ) != nil {
                    return true
                }
                let foldedCandidate = candidate.decomposedStringWithCompatibilityMapping
                if foldedCandidate.range(
                    of: query.compatibilityFolded,
                    options: [.anchored, .caseInsensitive, .diacriticInsensitive]
                ) != nil {
                    return true
                }
            }
        }
        return false
    }

    /// Matches TextCache's Foundation `.caseInsensitive` check as well as
    /// SQLite's scalar-level `instr(lower(text), lower(query))` fallback
    /// (for example matching `"👨"` inside a ZWJ family emoji or `"ह"` inside `"हिंदी"`).
    private static func containsLiteralMatch(in text: String, needle: String) -> Bool {
        if text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
            return true
        }
        let foldedText = text.decomposedStringWithCompatibilityMapping
        let foldedNeedle = needle.decomposedStringWithCompatibilityMapping
        if foldedText.range(of: foldedNeedle, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
            return true
        }
        return containsUnicodeScalars(
            in: text.lowercased().unicodeScalars,
            needle: needle.lowercased().unicodeScalars
        )
    }

    private static func containsUnicodeScalars(
        in haystack: String.UnicodeScalarView,
        needle: String.UnicodeScalarView
    ) -> Bool {
        let needleScalars = Array(needle)
        guard !needleScalars.isEmpty else { return false }
        let haystackScalars = Array(haystack)
        guard needleScalars.count <= haystackScalars.count else { return false }

        let limit = haystackScalars.count - needleScalars.count
        for start in 0...limit {
            var matched = true
            for offset in 0..<needleScalars.count {
                if haystackScalars[start + offset] != needleScalars[offset] {
                    matched = false
                    break
                }
            }
            if matched { return true }
        }
        return false
    }
}

nonisolated struct SearchTextLine: Codable, Sendable {
    let text: String
    let rect: CGRect
    let words: [SearchTextWord]
}

nonisolated struct SearchTextWord: Codable, Sendable {
    let text: String
    let rect: CGRect
}
