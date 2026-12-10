import CoreGraphics
import XCTest
@testable import JustNow

final class SearchTextLayoutTests: XCTestCase {
    // MARK: - Tokeniser

    func testTokeniserLowercasesAndSplitsOnNonAlphanumerics() {
        XCTAssertEqual(
            SearchQueryTokeniser.tokens(from: "Hello, World! v2.1_beta"),
            ["hello", "world", "v2", "1", "beta"]
        )
    }

    func testTokeniserReturnsNothingForPunctuationOrWhitespaceOnlyInput() {
        XCTAssertEqual(SearchQueryTokeniser.tokens(from: ""), [])
        XCTAssertEqual(SearchQueryTokeniser.tokens(from: "   "), [])
        XCTAssertEqual(SearchQueryTokeniser.tokens(from: "... !!! ---"), [])
    }

    // MARK: - highlightRects

    func testEmptyAndWhitespaceQueriesHighlightNothing() {
        let layout = makeLayout()

        XCTAssertEqual(layout.highlightRects(matching: ""), [])
        XCTAssertEqual(layout.highlightRects(matching: "   \n"), [])
    }

    func testNoMatchReturnsEmpty() {
        let layout = makeLayout()

        XCTAssertEqual(layout.highlightRects(matching: "zebra"), [])
    }

    func testHighlightRectsPreferWordBoxesForPrefixMatches() {
        let layout = makeLayout()

        XCTAssertEqual(layout.highlightRects(matching: "men"), [menuRect])
        XCTAssertEqual(layout.highlightRects(matching: "menu bar"), [menuRect, barRect])
    }

    func testMatchingIsCaseInsensitive() {
        let layout = makeLayout()

        XCTAssertEqual(layout.highlightRects(matching: "MENU"), [menuRect])
    }

    func testDiacriticInsensitiveSearchResultsHighlightTheirMatchingWords() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchHighlightTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = TextCache(directory: directory)

        // FTS removes diacritics. Exercise both directions and a prefix so a
        // returned result cannot silently lose its word-level highlights.
        for (words, query) in [
            (["Café", "résumé"], "CAFE res"),
            (["Cafe", "resume"], "café rés"),
            (["Cafe\u{301}", "re\u{301}sume\u{301}"], "cafe resume")
        ] {
            let id = UUID()
            let text = words.joined(separator: " ")
            await cache.setText(text, for: id, timestamp: Date())
            let results = try await cache.searchFrameIDs(matching: query, limit: 10)
            XCTAssertTrue(results.contains(id))

            let layout = SearchTextLayout(lines: [SearchTextLine(
                text: text,
                rect: CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.1),
                words: [
                    SearchTextWord(text: words[0], rect: menuRect),
                    SearchTextWord(text: words[1], rect: barRect)
                ]
            )])
            XCTAssertEqual(layout.highlightRects(matching: query), [menuRect, barRect])
        }
    }

    /// Multi-token queries use union semantics per word: a word matching any
    /// query token is highlighted, even when other tokens miss entirely.
    func testMultiTokenQueryHighlightsWordsMatchingAnyToken() {
        let layout = makeLayout()

        XCTAssertEqual(layout.highlightRects(matching: "menu zzz"), [menuRect])
    }

    func testASCIIPrefixHitDoesNotHideUnsegmentedSubstringHit() {
        let line = SearchTextLine(
            text: "chrome 東京都庁",
            rect: CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.1),
            words: [
                SearchTextWord(text: "chrome", rect: menuRect),
                SearchTextWord(text: "東京都庁", rect: barRect)
            ]
        )
        let layout = SearchTextLayout(lines: [line])

        XCTAssertEqual(layout.highlightRects(matching: "chrome 京都"), [menuRect, barRect])
        XCTAssertEqual(layout.highlightRects(matching: "京都"), [barRect])
        // Keep ASCII tokens as prefixes, even alongside a non-ASCII match.
        XCTAssertEqual(layout.highlightRects(matching: "rome 京都"), [barRect])
        XCTAssertEqual(layout.highlightRects(matching: "chrome 大阪"), [menuRect])
    }

    func testWordHitSuppressesLineFallbackOnlyForThatLine() {
        let wordedLine = SearchTextLine(
            text: "Menu bar",
            rect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.1),
            words: [SearchTextWord(text: "Menu", rect: menuRect)]
        )
        let wordlessLineRect = CGRect(x: 0.1, y: 0.4, width: 0.4, height: 0.1)
        let wordlessLine = SearchTextLine(
            text: "Menu preferences pane",
            rect: wordlessLineRect,
            words: []
        )
        let layout = SearchTextLayout(lines: [wordedLine, wordlessLine])

        XCTAssertEqual(layout.highlightRects(matching: "menu"), [menuRect, wordlessLineRect])
    }

    func testFallsBackToLineRectWhenWordBoxesAreMissing() {
        let lineRect = CGRect(x: 0.18, y: 0.34, width: 0.4, height: 0.11)
        let layout = SearchTextLayout(
            lines: [
                SearchTextLine(text: "Window capture paused", rect: lineRect, words: [])
            ]
        )

        XCTAssertEqual(layout.highlightRects(matching: "capture"), [lineRect])
    }

    func testPunctuationOnlyQueryFallsBackToSubstringMatch() {
        let lineRect = CGRect(x: 0.14, y: 0.3, width: 0.42, height: 0.1)
        let layout = SearchTextLayout(
            lines: [
                SearchTextLine(text: "Loading...", rect: lineRect, words: [])
            ]
        )

        XCTAssertEqual(layout.highlightRects(matching: "..."), [lineRect])
        XCTAssertEqual(layout.highlightRects(matching: "!!!"), [])
    }

    func testEmptyLayoutIsEmptyAndHighlightsNothing() {
        let layout = SearchTextLayout(lines: [])

        XCTAssertTrue(layout.isEmpty)
        XCTAssertEqual(layout.highlightRects(matching: "anything"), [])
    }

    func testUnicodeSearchHitsProduceHighlights() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchUnicodeParityTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = TextCache(directory: directory)

        let cases: [(text: String, query: String)] = [
            ("STRASSE", "straße"),
            ("strasse", "straße"),
            ("straße", "STRASSE"),
            ("straße", "strasse"),
            ("ΟΔΟΣ", "οδος"),
            ("οδος", "ΟΔΟΣ"),
            ("हिंदी", "ह"),
            ("👨‍👩‍👧", "👨"),
            ("find", "ﬁnd"),
            ("ﬁnd", "find"),
            ("temp kelvin 300", "temp \u{212A}"),
            ("alpha a\u{0305}bc", "alpha abc"),
            ("alpha abc", "alpha a\u{0305}bc"),
        ]

        for (index, pair) in cases.enumerated() {
            let id = UUID()
            await cache.setText(pair.text, for: id, timestamp: Date().addingTimeInterval(Double(index)))
            let matches = try await cache.searchFrameIDs(matching: pair.query, limit: 20)
            if matches.contains(id) {
                let words = pair.text.split(separator: " ").enumerated().map { wordIndex, token in
                    SearchTextWord(
                        text: String(token),
                        rect: CGRect(x: 0.1 + Double(wordIndex) * 0.2, y: 0.5, width: 0.15, height: 0.08)
                    )
                }
                let layout = SearchTextLayout(lines: [
                    SearchTextLine(
                        text: pair.text,
                        rect: CGRect(x: 0.1, y: 0.5, width: 0.8, height: 0.1),
                        words: words
                    )
                ])
                XCTAssertFalse(
                    layout.highlightRects(matching: pair.query).isEmpty,
                    "TextCache matched text=\(pair.text.debugDescription) for query=\(pair.query.debugDescription) but highlightRects was empty"
                )
            }
        }
    }

    func testSearchHighlightParityAcrossSeededUnicodeAndHostileQueries() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchDifferentialFuzz-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = TextCache(directory: directory)

        let corpusTokens = [
            "chrome", "Café", "résumé", "straße", "STRASSE", "ΟΔΟΣ", "οδος",
            "東京都庁", "Привет", "мир", "हिंदी", "👨‍👩‍👧", "ﬁnd", "find",
            "kelvin", "\u{212A}elvin", "a\u{0305}bc", "alpha", "v2.1", "Loading...",
        ]
        let queryAtoms = [
            "chr", "cafe", "CAFE", "res", "straße", "STRASSE", "strasse",
            "οδος", "ΟΔΟΣ", "京都", "прив", "МИР", "ह", "👨", "ﬁnd", "find",
            "\u{212A}", "a\u{0305}bc", "abc", "...", "AND", "OR", "NOT", "NEAR",
            "\"quoted\"", "foo*", "(bar)", "col:val", "^hat", "", "   ",
        ]

        var rng = SeededGenerator(seed: 0x5EED_CAFE_2026)
        var documents: [(id: UUID, layout: SearchTextLayout, text: String)] = []

        for docIndex in 0..<24 {
            let wordCount = Int(rng.next() % 4) + 1
            let selected = (0..<wordCount).map { _ in
                corpusTokens[Int(rng.next() % UInt64(corpusTokens.count))]
            }
            let text = selected.joined(separator: " ")
            let id = UUID()
            await cache.setText(text, for: id, timestamp: Date().addingTimeInterval(Double(docIndex)))
            let words = selected.enumerated().map { idx, token in
                SearchTextWord(
                    text: token,
                    rect: CGRect(x: 0.05 + Double(idx) * 0.2, y: 0.4, width: 0.18, height: 0.08)
                )
            }
            let layout = SearchTextLayout(lines: [
                SearchTextLine(text: text, rect: CGRect(x: 0.05, y: 0.4, width: 0.9, height: 0.1), words: words)
            ])
            documents.append((id: id, layout: layout, text: text))
        }

        let byID = Dictionary(uniqueKeysWithValues: documents.map { ($0.id, $0) })

        for iteration in 0..<120 {
            let termCount = Int(rng.next() % 2) + 1
            let query = (0..<termCount).map { _ in
                queryAtoms[Int(rng.next() % UInt64(queryAtoms.count))]
            }.joined(separator: " ")

            let matchedIDs = try await cache.searchFrameIDs(matching: query, limit: 50)
            for id in matchedIDs {
                let doc = try XCTUnwrap(byID[id])
                let rects = doc.layout.highlightRects(matching: query)
                XCTAssertFalse(
                    rects.isEmpty,
                    "Seeded parity failure at iteration \(iteration): query=\(query.debugDescription) matched text=\(doc.text.debugDescription) with no highlights"
                )
            }
        }
    }

    func testPunctuationOnlyHighlightMatchesLiteralSearchWithoutCompatibilityFolding() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchPunctuationTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = TextCache(directory: directory)

        let asciiID = UUID()
        let fullwidthID = UUID()
        await cache.setText("!", for: asciiID, timestamp: Date())
        await cache.setText("！", for: fullwidthID, timestamp: Date())
        let matched = try await cache.searchFrameIDs(matching: "!", limit: 10)
        XCTAssertEqual(matched, [asciiID])

        let asciiRect = CGRect(x: 0.1, y: 0.2, width: 0.2, height: 0.1)
        let fullwidthRect = CGRect(x: 0.1, y: 0.6, width: 0.2, height: 0.1)
        let layout = SearchTextLayout(lines: [
            SearchTextLine(text: "!", rect: asciiRect, words: []),
            SearchTextLine(text: "！", rect: fullwidthRect, words: []),
        ])

        XCTAssertEqual(layout.highlightRects(matching: "!"), [asciiRect])
        XCTAssertEqual(layout.highlightRects(matching: "！"), [fullwidthRect])
    }

    func testASCIIQueryHighlightsFTSCombiningMarkSplitWithoutWordBoxes() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchCombiningSplitTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = TextCache(directory: directory)

        let id = UUID()
        await cache.setText("a\u{0305}bc", for: id, timestamp: Date())
        let matched = try await cache.searchFrameIDs(matching: "bc", limit: 10)
        XCTAssertTrue(matched.contains(id))

        let combiningRect = CGRect(x: 0.1, y: 0.3, width: 0.4, height: 0.1)
        let asciiRect = CGRect(x: 0.1, y: 0.6, width: 0.4, height: 0.1)
        let layout = SearchTextLayout(lines: [
            SearchTextLine(text: "a\u{0305}bc", rect: combiningRect, words: []),
            SearchTextLine(text: "abc", rect: asciiRect, words: []),
        ])

        XCTAssertEqual(layout.highlightRects(matching: "bc"), [combiningRect])
    }

    // MARK: - Fixtures

    private let menuRect = CGRect(x: 0.12, y: 0.55, width: 0.14, height: 0.08)
    private let barRect = CGRect(x: 0.28, y: 0.55, width: 0.1, height: 0.08)

    private func makeLayout() -> SearchTextLayout {
        SearchTextLayout(
            lines: [
                SearchTextLine(
                    text: "Menu bar",
                    rect: CGRect(x: 0.1, y: 0.52, width: 0.32, height: 0.12),
                    words: [
                        SearchTextWord(text: "Menu", rect: menuRect),
                        SearchTextWord(text: "bar", rect: barRect)
                    ]
                )
            ]
        )
    }
}
