import CoreGraphics
import Foundation
import SQLite3
import XCTest
@testable import JustNow

final class TextCacheTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TextCacheTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    func testLegacyHighlightLayoutIsRegeneratedWithoutLosingIndexedText() async throws {
        let cache = TextCache(directory: directory)
        let frameID = UUID()
        await cache.setText("Menu bar", for: frameID)
        let linesJSON = String(decoding: try JSONEncoder().encode(makeLayout().lines), as: UTF8.self)
        let legacyJSON = "{\"lines\":\(linesJSON)}"
        let database = try openTestDatabase()
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(database,
            "INSERT INTO frame_search_layout(frame_id, updated_at, layout_json) VALUES (?, 0, ?);",
            -1, &statement, nil), SQLITE_OK)
        let insert = try XCTUnwrap(statement)
        defer { sqlite3_finalize(insert) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(insert, 1, frameID.uuidString, -1, transient)
        sqlite3_bind_text(insert, 2, legacyJSON, -1, transient)
        XCTAssertEqual(sqlite3_step(insert), SQLITE_DONE)

        let staleLayout = await cache.getSearchLayout(for: frameID)
        XCTAssertNil(staleLayout, "Old accurate-OCR boxes must not suppress index-matching highlights")
        let hits = try await cache.searchFrameIDs(matching: "menu")
        XCTAssertEqual(hits, [frameID], "Discarding derived boxes must preserve the search index")
        await cache.setSearchLayout(makeLayout(), for: frameID)
        let freshLayout = await cache.getSearchLayout(for: frameID)
        XCTAssertEqual(freshLayout?.highlightRects(matching: "menu"), [
            CGRect(x: 0.1, y: 0.5, width: 0.14, height: 0.1)
        ])
    }

    /// The first write can skip the expensive FTS delete only because startup
    /// repair removes any FTS-only row before the cache accepts new writes.
    func testStartupRepairRemovesOrphanedFTSRowBeforeFirstPrimaryWrite() async throws {
        let frameID = UUID()
        do {
            let cache = TextCache(directory: directory)
            _ = await cache.count
        }

        do {
            let connection = try openTestDatabase()
            defer { sqlite3_close(connection) }
            XCTAssertEqual(sqlite3_exec(
                connection,
                "INSERT INTO frame_text_fts(frame_id, text) VALUES ('\(frameID.uuidString)', 'stale orphan');",
                nil, nil, nil
            ), SQLITE_OK)
        }

        let repaired = TextCache(directory: directory)
        await repaired.setText("fresh content", for: frameID)

        let staleHits = try await repaired.searchFrameIDs(matching: "stale")
        let freshHits = try await repaired.searchFrameIDs(matching: "fresh")
        XCTAssertTrue(staleHits.isEmpty)
        XCTAssertEqual(freshHits, [frameID])
    }

    func testEmptyTextOverwriteAndRemoveReinsertKeepOneFTSRow() async throws {
        let cache = TextCache(directory: directory)
        let frameID = UUID()
        await cache.setText("", for: frameID)
        await cache.setText("first contents", for: frameID)
        await cache.removeText(for: frameID)
        await cache.setText("", for: frameID)
        await cache.setText("replacement contents", for: frameID)

        let staleHits = try await cache.searchFrameIDs(matching: "first")
        let freshHits = try await cache.searchFrameIDs(matching: "replacement")
        XCTAssertTrue(staleHits.isEmpty)
        XCTAssertEqual(freshHits, [frameID])

        let connection = try openTestDatabase(flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(connection) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(
            connection,
            "SELECT COUNT(*) FROM frame_text_fts WHERE frame_id = '\(frameID.uuidString)';",
            -1, &statement, nil
        ), SQLITE_OK)
        let count = try XCTUnwrap(statement)
        defer { sqlite3_finalize(count) }
        XCTAssertEqual(sqlite3_step(count), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(count, 0), 1)
    }

    /// Search resolves FTS hits through an in-memory rowid map. SQLite hands
    /// a deleted newest row's rowid to the next insert, and rows written by
    /// another connection are not in the map, yet every hit must resolve to
    /// the frame that owns its row now.
    func testSearchResolvesReusedAndExternallyWrittenFTSRows() async throws {
        let cache = TextCache(directory: directory)
        let kept = UUID()
        let removed = UUID()
        let replacement = UUID()
        await cache.setText("alpha shared", for: kept)
        await cache.setText("bravo shared", for: removed)
        await cache.removeText(for: removed)
        await cache.setText("charlie shared", for: replacement)
        let ownWritesShared = try await cache.searchFrameIDs(matching: "shared")
        let ownWritesMisses = await cache.ftsRowIDMissCountForTesting()
        XCTAssertEqual(ownWritesShared, [kept, replacement])
        XCTAssertEqual(ownWritesMisses, 0, "The cache's own writes must resolve from the rowid map")

        let external = UUID()
        let connection = try openTestDatabase()
        XCTAssertEqual(sqlite3_exec(connection, """
            INSERT INTO frame_text(frame_id, timestamp, text) VALUES ('\(external.uuidString)', 0, 'delta shared');
            INSERT INTO frame_text_fts(frame_id, text) VALUES ('\(external.uuidString)', 'delta shared');
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(connection)

        let shared = try await cache.searchFrameIDs(matching: "shared")
        let bravo = try await cache.searchFrameIDs(matching: "bravo")
        let charlie = try await cache.searchFrameIDs(matching: "charlie")
        XCTAssertEqual(shared, [kept, replacement, external])
        XCTAssertTrue(bravo.isEmpty)
        XCTAssertEqual(charlie, [replacement])
        let reopenedShared = try await TextCache(directory: directory).searchFrameIDs(matching: "shared")
        XCTAssertEqual(reopenedShared, [kept, replacement, external])
    }

    /// A search can load the rowid map before the background open migrates
    /// legacy JSON text. The migrated rows must still resolve from the map.
    func testLegacyJSONMigratedAfterEarlySearchResolvesFromRowIDMap() async throws {
        let legacyFrame = UUID()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([legacyFrame: "legacy echo"])
            .write(to: directory.appendingPathComponent("text_cache.json"))
        let cache = TextCache(directory: directory)
        var hits = try await cache.searchFrameIDs(matching: "echo")
        for _ in 0..<200 where hits.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
            hits = try await cache.searchFrameIDs(matching: "echo")
        }
        let misses = await cache.ftsRowIDMissCountForTesting()
        XCTAssertEqual(hits, [legacyFrame])
        XCTAssertEqual(misses, 0, "Migrated rows must resolve from the rowid map")
    }

    // MARK: Prefix index

    /// 1,100 frames span several build batches; even frames read
    /// "kappa lambda", odd frames "kilo lima".
    private func seedPrefixFrames(in cache: TextCache) async -> (even: Set<UUID>, odd: Set<UUID>) {
        var even = Set<UUID>()
        var odd = Set<UUID>()
        for index in 0..<1_100 {
            let id = UUID()
            if index.isMultiple(of: 2) {
                even.insert(id)
                await cache.setText("kappa lambda", for: id)
            } else {
                odd.insert(id)
                await cache.setText("kilo lima", for: id)
            }
        }
        return (even, odd)
    }

    private func assertPrefixQueries(
        _ cache: TextCache, even: Set<UUID>, odd: Set<UUID>, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let k = try await cache.searchFrameIDs(matching: "k")
        let ka = try await cache.searchFrameIDs(matching: "ka")
        let li = try await cache.searchFrameIDs(matching: "li")
        let twoTokens = try await cache.searchFrameIDs(matching: "ka la")
        let mixed = try await cache.searchFrameIDs(matching: "ka li")
        XCTAssertEqual(k, even.union(odd), file: file, line: line)
        XCTAssertEqual(ka, even, file: file, line: line)
        XCTAssertEqual(li, odd, file: file, line: line)
        XCTAssertEqual(twoTokens, even, file: file, line: line)
        XCTAssertTrue(mixed.isEmpty, file: file, line: line)
    }

    func testPrefixIndexBuildsForExistingStoreThenServesIdenticalResults() async throws {
        let (even, odd) = await seedPrefixFrames(in: TextCache(directory: directory, usesPrefixIndex: false))

        let cache = TextCache(directory: directory, usesPrefixIndex: true)
        try await assertPrefixQueries(cache, even: even, odd: odd)
        let ready = await cache.waitForPrefixIndexForTesting()
        XCTAssertTrue(ready)
        let searchesBefore = await cache.prefixIndexSearchCountForTesting()
        try await assertPrefixQueries(cache, even: even, odd: odd)
        let searchesAfter = await cache.prefixIndexSearchCountForTesting()
        XCTAssertEqual(searchesAfter - searchesBefore, 5, "Every query must use the verified prefix index")
    }

    func testPrefixIndexStaysInStepWithOverwriteRemoveReuseAndClear() async throws {
        let cache = TextCache(directory: directory, usesPrefixIndex: true)
        var (even, odd) = await seedPrefixFrames(in: cache)
        let ready = await cache.waitForPrefixIndexForTesting()
        XCTAssertTrue(ready)

        let overwritten = try XCTUnwrap(even.first)
        await cache.setText("zulu", for: overwritten)
        even.remove(overwritten)
        let removed = try XCTUnwrap(odd.first)
        await cache.removeText(for: removed)
        odd.remove(removed)
        // The newest row's rowid is reused by the next insert.
        let newest = UUID()
        await cache.setText("kappa lambda", for: newest)
        await cache.removeText(for: newest)
        let reused = UUID()
        await cache.setText("kilo lima", for: reused)
        odd.insert(reused)

        let searchesBeforeWrites = await cache.prefixIndexSearchCountForTesting()
        try await assertPrefixQueries(cache, even: even, odd: odd)
        let zulu = try await cache.searchFrameIDs(matching: "zu")
        let searchesAfterWrites = await cache.prefixIndexSearchCountForTesting()
        XCTAssertEqual(zulu, [overwritten])
        XCTAssertEqual(searchesAfterWrites - searchesBeforeWrites, 6, "The app's own writes must not void the index")

        try await cache.clear()
        let cleared = try await cache.searchFrameIDs(matching: "k")
        XCTAssertTrue(cleared.isEmpty)
        let afterClear = UUID()
        await cache.setText("kappa", for: afterClear)
        let searchesBefore = await cache.prefixIndexSearchCountForTesting()
        let found = try await cache.searchFrameIDs(matching: "ka")
        let searchesAfter = await cache.prefixIndexSearchCountForTesting()
        XCTAssertEqual(found, [afterClear])
        XCTAssertEqual(searchesAfter - searchesBefore, 1)
    }

    /// Repair renumbers frame_text_fts rows; a copy still marked complete
    /// would resolve an overwritten frame's hits to a rowid that is gone.
    func testPrefixIndexIsRebuiltAfterFTSRepair() async throws {
        let (even, odd) = await seedPrefixFrames(in: TextCache(directory: directory, usesPrefixIndex: false))
        let cache = TextCache(directory: directory, usesPrefixIndex: true)
        let ready = await cache.waitForPrefixIndexForTesting()
        XCTAssertTrue(ready)
        let overwritten = try XCTUnwrap(even.first)
        await cache.setText("omega", for: overwritten)
        let hitsBeforeRepair = try await cache.searchFrameIDs(matching: "om")
        XCTAssertEqual(hitsBeforeRepair, [overwritten])

        let drifted = try XCTUnwrap(odd.first)
        let connection = try openTestDatabase()
        XCTAssertEqual(sqlite3_exec(
            connection, "DELETE FROM frame_text_fts WHERE frame_id = '\(drifted.uuidString)';", nil, nil, nil
        ), SQLITE_OK)
        sqlite3_close(connection)

        let repaired = TextCache(directory: directory, usesPrefixIndex: true)
        let hitsAfterRepair = try await repaired.searchFrameIDs(matching: "om")
        XCTAssertEqual(hitsAfterRepair, [overwritten])
        let rebuilt = await repaired.waitForPrefixIndexForTesting()
        XCTAssertTrue(rebuilt)
        let searchesBefore = await repaired.prefixIndexSearchCountForTesting()
        let rebuiltHits = try await repaired.searchFrameIDs(matching: "om")
        let searchesAfter = await repaired.prefixIndexSearchCountForTesting()
        XCTAssertEqual(rebuiltHits, [overwritten])
        XCTAssertEqual(searchesAfter - searchesBefore, 1)
    }

    /// A build killed between batches resumes from its committed progress,
    /// and a text write that bypasses TextCache (an older app version, or
    /// another connection) voids the index until it is rebuilt.
    func testPrefixIndexResumesInterruptedBuildAndRebuildsAfterOutsideWrite() async throws {
        let interrupted = TextCache(directory: directory, usesPrefixIndex: false)
        let (even, odd) = await seedPrefixFrames(in: interrupted)
        await interrupted.setPrefixIndexBatchLimitForTesting(1)
        await interrupted.setPrefixIndexEnabled(true)
        let finished = await interrupted.waitForPrefixIndexForTesting()
        XCTAssertFalse(finished)
        let connection = try openTestDatabase()
        XCTAssertEqual(prefixState(connection).hasSuffix(",0"), true)
        XCTAssertNotEqual(prefixState(connection), "-1,0", "One batch must be committed before the stop")
        sqlite3_close(connection)
        let resumed = TextCache(directory: directory, usesPrefixIndex: true)
        try await assertPrefixQueries(resumed, even: even, odd: odd)
        let resumedReady = await resumed.waitForPrefixIndexForTesting()
        XCTAssertTrue(resumedReady)
        try await assertPrefixQueries(resumed, even: even, odd: odd)

        let outside = UUID()
        let writer = try openTestDatabase()
        XCTAssertEqual(sqlite3_exec(writer, """
            INSERT INTO frame_text(frame_id, timestamp, text) VALUES ('\(outside.uuidString)', 0, 'kappa');
            INSERT INTO frame_text_fts(frame_id, text) VALUES ('\(outside.uuidString)', 'kappa');
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(writer)
        let withOutside = try await resumed.searchFrameIDs(matching: "ka")
        XCTAssertEqual(withOutside, even.union([outside]))
        let rebuilt = await resumed.waitForPrefixIndexForTesting()
        XCTAssertTrue(rebuilt)
        let searchesBefore = await resumed.prefixIndexSearchCountForTesting()
        let rebuiltHits = try await resumed.searchFrameIDs(matching: "ka")
        let searchesAfter = await resumed.prefixIndexSearchCountForTesting()
        XCTAssertEqual(rebuiltHits, even.union([outside]))
        XCTAssertEqual(searchesAfter - searchesBefore, 1)
    }

    /// Tables, triggers and shadow tables that belong to the prefix index.
    private func prefixSchemaObjectCount() throws -> Int {
        let connection = try openTestDatabase(flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(connection) }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        sqlite3_prepare_v2(connection, "SELECT COUNT(*) FROM sqlite_schema WHERE name LIKE 'frame_text_prefix%';", -1, &statement, nil)
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int(statement, 0)) : -1
    }

    /// Main file size once the write-ahead log is folded back in.
    private func checkpointedDatabaseSize() throws -> Int {
        let connection = try openTestDatabase()
        XCTAssertEqual(sqlite3_exec(connection, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(connection)
        return try XCTUnwrap(FileManager.default.attributesOfItem(atPath: databaseURL.path)[.size] as? Int)
    }

    /// The Faster search setting is off by default: no index, no triggers.
    /// Turning it on builds the index in the background while the existing
    /// search serves; turning it off removes everything and shrinks the file.
    func testFasterSearchSettingBuildsThenRemovesIndexAndReclaimsSpace() async throws {
        let cache = TextCache(directory: directory)
        let (even, odd) = await seedPrefixFrames(in: cache)
        XCTAssertEqual(try prefixSchemaObjectCount(), 0)

        await cache.setPrefixIndexEnabled(true)
        XCTAssertGreaterThan(try prefixSchemaObjectCount(), 0)
        try await assertPrefixQueries(cache, even: even, odd: odd)
        let ready = await cache.waitForPrefixIndexForTesting()
        XCTAssertTrue(ready)
        let searchesBefore = await cache.prefixIndexSearchCountForTesting()
        try await assertPrefixQueries(cache, even: even, odd: odd)
        let searchesWithIndex = await cache.prefixIndexSearchCountForTesting()
        XCTAssertEqual(searchesWithIndex - searchesBefore, 5)
        let sizeWithIndex = try checkpointedDatabaseSize()

        await cache.setPrefixIndexEnabled(false)
        XCTAssertEqual(try prefixSchemaObjectCount(), 0)
        try await assertPrefixQueries(cache, even: even, odd: odd)
        let searchesAfterOff = await cache.prefixIndexSearchCountForTesting()
        XCTAssertEqual(searchesAfterOff, searchesWithIndex, "Search must fall back as soon as the setting is off")
        let sizeWithoutIndex = try checkpointedDatabaseSize()
        XCTAssertLessThan(sizeWithoutIndex, sizeWithIndex)
        let added = UUID()
        await cache.setText("kappa", for: added)
        let hits = try await cache.searchFrameIDs(matching: "ka")
        XCTAssertEqual(hits, even.union([added]))
    }

    /// Flipping the setting while a build is pending or running must leave
    /// either no index or a verified one, never a half-built one in use.
    func testFasterSearchSettingFlippedDuringBuild() async throws {
        let cache = TextCache(directory: directory)
        let (even, odd) = await seedPrefixFrames(in: cache)

        await cache.setPrefixIndexEnabled(true)
        await cache.setPrefixIndexEnabled(false)
        XCTAssertEqual(try prefixSchemaObjectCount(), 0)
        try await assertPrefixQueries(cache, even: even, odd: odd)
        let searchesWhileOff = await cache.prefixIndexSearchCountForTesting()
        XCTAssertEqual(searchesWhileOff, 0)

        await cache.setPrefixIndexEnabled(true)
        await cache.setPrefixIndexEnabled(false)
        await cache.setPrefixIndexEnabled(true)
        try await assertPrefixQueries(cache, even: even, odd: odd)
        let ready = await cache.waitForPrefixIndexForTesting()
        XCTAssertTrue(ready)
        let searchesBefore = await cache.prefixIndexSearchCountForTesting()
        try await assertPrefixQueries(cache, even: even, odd: odd)
        let searchesAfter = await cache.prefixIndexSearchCountForTesting()
        XCTAssertEqual(searchesAfter - searchesBefore, 5)
    }

    /// Builds a fresh verified index, then damages it from outside the app.
    private func damagePrefixIndex(_ cache: TextCache, with damage: String) async throws {
        await cache.setPrefixIndexEnabled(false)
        await cache.setPrefixIndexEnabled(true)
        let ready = await cache.waitForPrefixIndexForTesting()
        XCTAssertTrue(ready)
        let connection = try openTestDatabase()
        XCTAssertEqual(sqlite3_exec(connection, damage, nil, nil, nil), SQLITE_OK)
        sqlite3_close(connection)
    }

    /// The index shares the OCR write, prune and Clear transactions, so a
    /// damaged one must be removed rather than roll back the real data.
    private func assertDamagedPrefixIndexNeverBlocksData(
        _ damage: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let cache = TextCache(directory: directory, usesPrefixIndex: true)
        let kept = UUID()
        let stale = UUID()
        await cache.setText("kappa", for: kept)
        await cache.setText("kilo", for: stale)

        try await damagePrefixIndex(cache, with: damage)
        let searched = try await cache.searchFrameIDs(matching: "k")
        XCTAssertEqual(searched, [kept, stale], "search", file: file, line: line)

        try await damagePrefixIndex(cache, with: damage)
        let added = UUID()
        await cache.setText("kappa", for: added)
        let written = try await cache.searchFrameIDs(matching: "ka")
        XCTAssertEqual(written, [kept, added], "OCR write", file: file, line: line)
        XCTAssertEqual(try prefixSchemaObjectCount(), 0, file: file, line: line)

        try await damagePrefixIndex(cache, with: damage)
        await cache.prune(keepingFrameIDs: [kept, added])
        let pruned = try await cache.searchFrameIDs(matching: "k")
        XCTAssertEqual(pruned, [kept, added], "prune", file: file, line: line)

        try await damagePrefixIndex(cache, with: damage)
        try await cache.clear()
        let cleared = await cache.count
        XCTAssertEqual(cleared, 0, "Clear", file: file, line: line)

        // A store left damaged opens and accepts writes with either setting.
        try await damagePrefixIndex(cache, with: damage)
        for usesPrefixIndex in [false, true] {
            let reopened = TextCache(directory: directory, usesPrefixIndex: usesPrefixIndex)
            let frame = UUID()
            await reopened.setText("lima", for: frame)
            let hits = try await reopened.searchFrameIDs(matching: "li")
            XCTAssertTrue(hits.contains(frame), "reopen usesPrefixIndex=\(usesPrefixIndex)", file: file, line: line)
        }
    }

    /// Another connection can delete a frame and give its FTS rowid to a new
    /// one; the cached rowid map must not resolve the hit to the old frame.
    func testSearchReloadsRowIDMapAfterOutsideWrite() async throws {
        let cache = TextCache(directory: directory)
        let original = UUID()
        await cache.setText("kappa", for: original)
        let before = try await cache.searchFrameIDs(matching: "ka")
        XCTAssertEqual(before, [original])

        let replacement = UUID()
        let connection = try openTestDatabase()
        XCTAssertEqual(sqlite3_exec(connection, """
            DELETE FROM frame_text_fts WHERE frame_id = '\(original.uuidString)';
            DELETE FROM frame_text WHERE frame_id = '\(original.uuidString)';
            INSERT INTO frame_text(frame_id, timestamp, text) VALUES ('\(replacement.uuidString)', 0, 'zulu');
            INSERT INTO frame_text_fts(frame_id, text) VALUES ('\(replacement.uuidString)', 'zulu');
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(connection)

        let after = try await cache.searchFrameIDs(matching: "zu")
        XCTAssertEqual(after, [replacement])
    }

    /// One connection removes the index while another still expects it; the
    /// second's next write, prune or Clear, run as its first operation after
    /// the removal, must still succeed.
    func testIndexRemovedByAnotherConnectionNeverBlocksData() async throws {
        let cache = TextCache(directory: directory, usesPrefixIndex: true)
        let kept = UUID()
        let stale = UUID()
        await cache.setText("kappa", for: kept)
        await cache.setText("kilo", for: stale)

        func removeIndexFromAnotherConnection() async throws {
            await cache.setPrefixIndexEnabled(false)
            await cache.setPrefixIndexEnabled(true)
            let ready = await cache.waitForPrefixIndexForTesting()
            XCTAssertTrue(ready)
            let other = TextCache(directory: directory, usesPrefixIndex: false)
            var remaining = -1
            for _ in 0..<100 {
                remaining = try prefixSchemaObjectCount()
                if remaining == 0 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(remaining, 0)
            _ = await other.count
        }

        try await removeIndexFromAnotherConnection()
        let added = UUID()
        await cache.setText("kappa", for: added)
        let written = try await cache.searchFrameIDs(matching: "ka")
        XCTAssertEqual(written, [kept, added], "OCR write")

        try await removeIndexFromAnotherConnection()
        await cache.prune(keepingFrameIDs: [kept, added])
        let pruned = try await cache.searchFrameIDs(matching: "k")
        XCTAssertEqual(pruned, [kept, added], "prune")

        try await removeIndexFromAnotherConnection()
        try await cache.clear()
        let cleared = await cache.count
        XCTAssertEqual(cleared, 0, "Clear")
    }

    /// Another connection can run an older version's FTS repair after a
    /// search's data_version check but before its snapshot; that search must
    /// not resolve index hits through the renumbered rows.
    func testRepairBetweenVersionCheckAndSnapshotDoesNotUseIndex() async throws {
        let cache = TextCache(directory: directory, usesPrefixIndex: true)
        var expected: [String: UUID] = [:]
        var ids: [UUID] = []
        for word in ["alpha", "bravo", "charlie", "delta", "echo"] {
            let id = UUID()
            ids.append(id)
            await cache.setText(word, for: id)
            expected[word] = id
        }
        await cache.setText("alpha", for: ids[0])
        await cache.removeText(for: ids[1])
        expected["bravo"] = nil
        let ready = await cache.waitForPrefixIndexForTesting()
        XCTAssertTrue(ready)

        let databasePath = databaseURL.path
        await cache.setBeforeSearchSnapshotHookForTesting {
            var connection: OpaquePointer?
            guard sqlite3_open_v2(databasePath, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { return }
            // main's repairIndexIfNeeded, verbatim.
            sqlite3_exec(connection, """
                DELETE FROM frame_text_fts;
                INSERT INTO frame_text_fts(frame_id, text) SELECT frame_id, text FROM frame_text;
                """, nil, nil, nil)
            sqlite3_close(connection)
        }
        let hits = try await cache.searchFrameIDs(matching: "ch")
        XCTAssertEqual(hits, [try XCTUnwrap(expected["charlie"])])
        for (word, id) in expected {
            let later = try await cache.searchFrameIDs(matching: String(word.prefix(2)))
            XCTAssertEqual(later, [id], word)
        }
    }

    /// An older version's FTS repair rewrites frame_text_fts with new rowids
    /// and fires no trigger, so a reopened index must not resolve its hits
    /// through the renumbered rows.
    func testReopenRebuildsIndexAfterOlderVersionRepairRenumbersRows() async throws {
        let cache = TextCache(directory: directory, usesPrefixIndex: true)
        var expected: [String: UUID] = [:]
        let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel"]
        var ids: [UUID] = []
        for word in words {
            let id = UUID()
            ids.append(id)
            await cache.setText(word, for: id)
            expected[word] = id
        }
        // Churn moves rows to new rowids and leaves gaps.
        await cache.setText("alpha", for: ids[0])
        await cache.setText("charlie", for: ids[2])
        await cache.removeText(for: ids[3])
        expected["delta"] = nil
        let ready = await cache.waitForPrefixIndexForTesting()
        XCTAssertTrue(ready)

        // main's repairIndexIfNeeded, verbatim.
        let connection = try openTestDatabase()
        XCTAssertEqual(sqlite3_exec(connection, """
            DELETE FROM frame_text_fts;
            INSERT INTO frame_text_fts(frame_id, text) SELECT frame_id, text FROM frame_text;
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(connection)

        let reopened = TextCache(directory: directory, usesPrefixIndex: true)
        for (word, id) in expected {
            let hits = try await reopened.searchFrameIDs(matching: String(word.prefix(2)))
            XCTAssertEqual(hits, [id], "before validation: \(word)")
        }
        let rebuilt = await reopened.waitForPrefixIndexForTesting()
        XCTAssertTrue(rebuilt)
        let searchesBefore = await reopened.prefixIndexSearchCountForTesting()
        for (word, id) in expected {
            let hits = try await reopened.searchFrameIDs(matching: String(word.prefix(2)))
            XCTAssertEqual(hits, [id], "after validation: \(word)")
        }
        let searchesAfter = await reopened.prefixIndexSearchCountForTesting()
        XCTAssertEqual(searchesAfter - searchesBefore, expected.count)
    }

    private func prefixState(_ connection: OpaquePointer) -> String {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        sqlite3_prepare_v2(connection, "SELECT built_through || ',' || complete FROM frame_text_prefix_state;", -1, &statement, nil)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return "none" }
        return String(cString: text)
    }

    /// An older version writes through a plain connection; the triggers must
    /// void the index on each kind of write and empty it on Clear.
    func testTriggersVoidIndexOnOlderVersionWritesAndEmptyItOnClear() async throws {
        let cache = TextCache(directory: directory, usesPrefixIndex: true)
        let first = UUID()
        let second = UUID()
        await cache.setText("kappa", for: first)
        await cache.setText("kilo", for: second)
        let complete = "\(Int64.max),1"

        for write in [
            "UPDATE frame_text SET text = 'lima' WHERE frame_id = '\(first.uuidString)';",
            "DELETE FROM frame_text WHERE frame_id = '\(first.uuidString)';",
            "INSERT INTO frame_text(frame_id, timestamp, text) VALUES ('\(UUID().uuidString)', 0, 'mike');"
        ] {
            await cache.setPrefixIndexEnabled(false)
            await cache.setPrefixIndexEnabled(true)
            let ready = await cache.waitForPrefixIndexForTesting()
            XCTAssertTrue(ready)
            let connection = try openTestDatabase()
            XCTAssertEqual(prefixState(connection), complete)
            XCTAssertEqual(sqlite3_exec(connection, write, nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(prefixState(connection), "-1,0", write)
            sqlite3_close(connection)
        }

        await cache.setPrefixIndexEnabled(false)
        await cache.setPrefixIndexEnabled(true)
        let ready = await cache.waitForPrefixIndexForTesting()
        XCTAssertTrue(ready)
        let connection = try openTestDatabase()
        defer { sqlite3_close(connection) }
        // main's clear(), verbatim.
        XCTAssertEqual(sqlite3_exec(connection, """
            BEGIN IMMEDIATE;
            DELETE FROM frame_search_layout;
            DELETE FROM frame_text_fts;
            INSERT INTO frame_text_fts(frame_text_fts) VALUES('rebuild');
            DELETE FROM frame_text;
            COMMIT;
            """, nil, nil, nil), SQLITE_OK)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        sqlite3_prepare_v2(connection, "SELECT COUNT(*) FROM frame_text_prefix_fts;", -1, &statement, nil)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 0, "An older version's Clear must leave no indexed words")
    }

    func testMissingPrefixIndexTableNeverBlocksData() async throws {
        try await assertDamagedPrefixIndexNeverBlocksData("DROP TABLE frame_text_prefix_fts;")
    }

    func testMissingPrefixIndexStateNeverBlocksData() async throws {
        try await assertDamagedPrefixIndexNeverBlocksData("DROP TABLE frame_text_prefix_state;")
    }

    /// Relaunching with the setting off removes an index left from an
    /// earlier launch with it on.
    func testDisablingPrefixIndexRemovesItsTablesAndTriggers() async throws {
        let cache = TextCache(directory: directory, usesPrefixIndex: true)
        let frameID = UUID()
        await cache.setText("kappa", for: frameID)
        let ready = await cache.waitForPrefixIndexForTesting()
        XCTAssertTrue(ready)

        let disabled = TextCache(directory: directory, usesPrefixIndex: false)
        var remaining = -1
        for _ in 0..<100 {
            remaining = try prefixSchemaObjectCount()
            if remaining == 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(remaining, 0)
        let hits = try await disabled.searchFrameIDs(matching: "ka")
        XCTAssertEqual(hits, [frameID])
        await disabled.setText("kilo", for: UUID())
        let count = await disabled.count
        XCTAssertEqual(count, 2)
    }

    func testSearchSinceExcludesOlderFrames() async throws {
        let cache = TextCache(directory: directory)
        let oldest = UUID()
        let middle = UUID()
        let newest = UUID()
        await cache.setText("meeting notes", for: oldest, timestamp: Date(timeIntervalSince1970: 100))
        await cache.setText("meeting notes", for: middle, timestamp: Date(timeIntervalSince1970: 200))
        await cache.setText("meeting notes", for: newest, timestamp: Date(timeIntervalSince1970: 300))

        let hits = try await cache.searchFrameIDs(matching: "meeting")
        let sinceHits = try await cache.searchFrameIDs(
            matching: "meeting", since: Date(timeIntervalSince1970: 200)
        )

        XCTAssertEqual(hits, [oldest, middle, newest])
        XCTAssertEqual(sinceHits, [newest, middle], "`since` must exclude older frames")
    }

    func testLateOCRUpsertsCannotRegressExtendedSpanRecencyInSameRun() async throws {
        let cache = TextCache(directory: directory)
        let frameID = UUID()
        let original = Date(timeIntervalSince1970: 100)
        let extensionTimestamp = Date(timeIntervalSince1970: 500)
        let lateOCRTimestamp = Date(timeIntervalSince1970: 150)
        let layout = makeLayout()

        await cache.setText("first OCR", for: frameID, timestamp: original)
        await cache.setSearchLayout(layout, for: frameID, timestamp: original)
        await cache.updateTimestamp(for: frameID, timestamp: extensionTimestamp)

        // Simulate OCR/layout work that started before the exact-byte span
        // extension and completed afterwards with its older frame timestamp.
        await cache.setText("late OCR", for: frameID, timestamp: lateOCRTimestamp)
        await cache.setSearchLayout(layout, for: frameID, timestamp: lateOCRTimestamp)

        let recentHits = try await cache.searchFrameIDs(
            matching: "late OCR",
            since: Date(timeIntervalSince1970: 400)
        )
        XCTAssertEqual(recentHits, [frameID])
        let timestamps = try cachedTimestamps(for: frameID)
        XCTAssertEqual(timestamps.text, extensionTimestamp.timeIntervalSince1970, accuracy: 0.000_001)
        XCTAssertEqual(timestamps.layout, extensionTimestamp.timeIntervalSince1970, accuracy: 0.000_001)
    }

    func testBatchTimestampUpdateOnlyAdvancesExistingRows() async throws {
        let cache = TextCache(directory: directory)
        let stale = UUID()
        let newer = UUID()
        let unindexed = UUID()
        let layout = makeLayout()
        await cache.setText("stale", for: stale, timestamp: Date(timeIntervalSince1970: 100))
        await cache.setSearchLayout(layout, for: stale, timestamp: Date(timeIntervalSince1970: 100))
        await cache.setText("newer", for: newer, timestamp: Date(timeIntervalSince1970: 900))
        await cache.setSearchLayout(layout, for: newer, timestamp: Date(timeIntervalSince1970: 900))

        await cache.updateTimestamps([
            stale: Date(timeIntervalSince1970: 500),
            newer: Date(timeIntervalSince1970: 300),
            unindexed: Date(timeIntervalSince1970: 700),
        ])

        let staleTimestamps = try cachedTimestamps(for: stale)
        XCTAssertEqual(staleTimestamps.text, 500, accuracy: 0.000_001)
        XCTAssertEqual(staleTimestamps.layout, 500, accuracy: 0.000_001)
        let newerTimestamps = try cachedTimestamps(for: newer)
        XCTAssertEqual(newerTimestamps.text, 900, accuracy: 0.000_001)
        XCTAssertEqual(newerTimestamps.layout, 900, accuracy: 0.000_001)
        let hasUnindexedRecord = await cache.hasCachedRecord(for: unindexed)
        XCTAssertFalse(hasUnindexedRecord)
    }

    /// Cancellation observed before a search enters SQLite must surface as a
    /// CancellationError and leave the connection usable for the next write.
    /// Native benchmarking separately exercises cancellation during a scan.
    func testCancelledSearchBeforeEntryDoesNotPoisonSubsequentWrite() async throws {
        let cache = TextCache(directory: directory)
        let gate = SearchStartGate()
        let search = Task {
            await gate.wait()
            return try await cache.searchFrameIDs(matching: "cancelled")
        }
        search.cancel()
        await gate.open()

        do {
            _ = try await search.value
            XCTFail("Expected cancelled search to throw")
        } catch is CancellationError {
            // Entry cancellation is rejected before installing a handler.
        }

        let frameID = UUID()
        await cache.setText("post cancellation write", for: frameID)
        let hits = try await cache.searchFrameIDs(matching: "post")
        XCTAssertEqual(hits, [frameID])
    }

    func testCancellationInsideSQLiteRemovesHandlerBeforeOverwrite() async throws {
        let cache = TextCache(directory: directory)
        _ = await cache.count
        let frameID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let connection = try openTestDatabase()
        let seedSQL = """
            BEGIN IMMEDIATE;
            WITH RECURSIVE frames(n) AS (
                SELECT 1 UNION ALL SELECT n + 1 FROM frames WHERE n < 5000
            )
            INSERT INTO frame_text(frame_id, timestamp, text)
            SELECT printf('00000000-0000-0000-0000-%012d', n), n, 'scan 東京都庁 marker' FROM frames;
            INSERT INTO frame_text_fts(frame_id, text) SELECT frame_id, text FROM frame_text;
            COMMIT;
            """
        let seeded = sqlite3_exec(connection, seedSQL, nil, nil, nil)
        sqlite3_close(connection)
        XCTAssertEqual(seeded, SQLITE_OK)

        let reachedProgress = expectation(description: "SQLite reaches progress callback")
        reachedProgress.assertForOverFulfill = true
        await cache.setQueryProgressHookForTesting {
            reachedProgress.fulfill()
            withUnsafeCurrentTask { $0?.cancel() }
        }
        defer { Task { await cache.setQueryProgressHookForTesting(nil) } }
        let writesBeforeSearch = await cache.mutationTransactionCountForTesting()
        let search = Task {
            try await cache.searchFrameIDs(matching: "京都")
        }
        do {
            _ = try await search.value
            XCTFail("Expected cancellation from inside SQLite")
        } catch is CancellationError {}
        await fulfillment(of: [reachedProgress], timeout: 1)
        await cache.setQueryProgressHookForTesting(nil)
        let writesAfterSearch = await cache.mutationTransactionCountForTesting()
        XCTAssertEqual(writesAfterSearch, writesBeforeSearch)

        // Overwriting scans the populated FTS table, so a leaked cancelled
        // progress handler would interrupt this write rather than commit it.
        await cache.setText("replacement marker", for: frameID)
        let newHits = try await cache.searchFrameIDs(matching: "replacement")
        let oldHits = try await cache.searchFrameIDs(matching: "scan")
        XCTAssertEqual(newHits, [frameID])
        XCTAssertFalse(oldHits.contains(frameID))
    }

    /// Queries are user-controlled input that reaches SQL; quoting and
    /// injection-shaped strings must neither throw, corrupt the store, nor
    /// match unrelated frames.
    func testHostileQueriesAreHarmless() async throws {
        let cache = TextCache(directory: directory)
        let frameID = UUID()
        await cache.setText("ordinary contents", for: frameID)

        let injection = try await cache.searchFrameIDs(
            matching: "'; DROP TABLE frame_text;--"
        )
        let quotes = try await cache.searchFrameIDs(matching: "\"quoted\" phrase\"")
        XCTAssertTrue(injection.isEmpty)
        XCTAssertTrue(quotes.isEmpty)

        // The table must still exist and be writable/searchable afterwards.
        await cache.setText("still alive", for: UUID())
        let hits = try await cache.searchFrameIDs(matching: "ordinary")
        XCTAssertEqual(hits, [frameID])
        let count = await cache.count
        XCTAssertEqual(count, 2)
    }

    /// An FTS prefix hit elsewhere must not suppress the Unicode substring
    /// fallback: both snapshots are valid matches.
    func testUnicodeSubstringFallbackUnionsWithFTSPrefixHits() async throws {
        let cache = TextCache(directory: directory)
        let substringOnly = UUID()
        let prefixHit = UUID()
        await cache.setText("東京都庁", for: substringOnly, timestamp: Date(timeIntervalSince1970: 100))
        await cache.setText("京都旅行", for: prefixHit, timestamp: Date(timeIntervalSince1970: 200))

        let hits = try await cache.searchFrameIDs(matching: "京都")

        XCTAssertEqual(hits, [prefixHit, substringOnly])
    }

    /// Mixed queries retain FTS's token-AND/prefix contract while still
    /// returning a separate unsegmented-script substring match.
    func testMixedUnicodeQueryKeepsTokenANDAndFallbackMatches() async throws {
        let cache = TextCache(directory: directory)
        let ftsMatch = UUID()
        let substringMatch = UUID()
        let midTokenMiss = UUID()
        await cache.setText("京都旅行 planning", for: ftsMatch, timestamp: Date(timeIntervalSince1970: 100))
        await cache.setText("東京都 planning", for: substringMatch, timestamp: Date(timeIntervalSince1970: 200))
        await cache.setText("xchrome 東京都", for: midTokenMiss, timestamp: Date(timeIntervalSince1970: 300))

        let hits = try await cache.searchFrameIDs(matching: "京都 planning")

        XCTAssertEqual(hits, [substringMatch, ftsMatch])
        let missingToken = try await cache.searchFrameIDs(matching: "京都 missing")
        XCTAssertEqual(missingToken, [], "The ASCII token must still be required")
        let recentLimited = try await cache.searchFrameIDs(
            matching: "京都 planning",
            since: Date(timeIntervalSince1970: 150)
        )
        XCTAssertEqual(recentLimited, [substringMatch])
        let midTokenHits = try await cache.searchFrameIDs(matching: "chrome 京都")
        XCTAssertEqual(
            midTokenHits,
            [],
            "Literal Unicode fallback must not turn an ASCII mid-token into a match"
        )
        let punctuated = try await cache.searchFrameIDs(matching: "京都, planning")
        XCTAssertEqual(
            punctuated,
            [substringMatch, ftsMatch],
            "Unicode token matching must not depend on query punctuation or spacing"
        )

        let asciiPrefix = UUID()
        await cache.setText("chromebook 東京都", for: asciiPrefix)
        let prefixHits = try await cache.searchFrameIDs(matching: "chrome 京都")
        XCTAssertEqual(prefixHits, [asciiPrefix])
    }

    /// Mid-token matches cannot be rescued by FTS prefixes. Unicode case
    /// folding must therefore work in the substring path itself.
    func testUnicodeSubstringSearchMatchesBothCasesAcrossLatinAndCyrillic() async throws {
        let cache = TextCache(directory: directory)
        let latinLowercase = UUID()
        let latinUppercase = UUID()
        let cyrillicMixedCase = UUID()
        let cyrillicUppercase = UUID()
        await cache.setText("xcafé", for: latinLowercase, timestamp: Date(timeIntervalSince1970: 100))
        await cache.setText("xCAFÉ", for: latinUppercase, timestamp: Date(timeIntervalSince1970: 200))
        await cache.setText("xxПривет", for: cyrillicMixedCase, timestamp: Date(timeIntervalSince1970: 300))
        await cache.setText("xxПРИВЕТ", for: cyrillicUppercase, timestamp: Date(timeIntervalSince1970: 400))

        for query in ["café", "CAFÉ"] {
            let hits = try await cache.searchFrameIDs(matching: query)
            XCTAssertEqual(hits, [latinUppercase, latinLowercase], "Query: \(query)")
        }
        for query in ["привет", "Привет", "ПРИВЕТ"] {
            let hits = try await cache.searchFrameIDs(matching: query)
            XCTAssertEqual(hits, [cyrillicUppercase, cyrillicMixedCase], "Query: \(query)")
        }
    }

    /// Each token may match by prefix or Unicode substring independently;
    /// a whole-query FTS union cannot supply this mixed match.
    func testMixedUnicodeQueryCombinesAccentFoldedPrefixAndSubstring() async throws {
        let cache = TextCache(directory: directory)
        let mixedMatch = UUID()
        let asciiMidTokenMiss = UUID()
        let asciiPrefixMatch = UUID()
        let missingUnicodeToken = UUID()
        await cache.setText("cafeteria 東京都", for: mixedMatch, timestamp: Date(timeIntervalSince1970: 100))
        await cache.setText("xchrome 東京都", for: asciiMidTokenMiss, timestamp: Date(timeIntervalSince1970: 200))
        await cache.setText("chromebook 東京都", for: asciiPrefixMatch, timestamp: Date(timeIntervalSince1970: 300))
        await cache.setText("cafeteria chrome", for: missingUnicodeToken, timestamp: Date(timeIntervalSince1970: 400))

        let accentedHits = try await cache.searchFrameIDs(matching: "café 京都")
        XCTAssertEqual(accentedHits, [mixedMatch])
        let unaccentedHits = try await cache.searchFrameIDs(matching: "cafe 京都")
        XCTAssertEqual(unaccentedHits, [mixedMatch])
        let asciiHits = try await cache.searchFrameIDs(matching: "chrome 京都")
        XCTAssertEqual(
            asciiHits,
            [asciiPrefixMatch],
            "ASCII tokens remain prefix-only, and every query token is required"
        )
    }

    func testUnicodeTokenClassificationPrecedesCaseFolding() async throws {
        let cache = TextCache(directory: directory)
        let frameID = UUID()
        await cache.setText("xxkelvin 東京都", for: frameID)

        // The Kelvin sign lowercases to ASCII k, but remains a Unicode token
        // eligible for substring matching. An actual ASCII k stays FTS-only.
        let unicodeHits = try await cache.searchFrameIDs(matching: "K 京都")
        let asciiHits = try await cache.searchFrameIDs(matching: "k 京都")
        XCTAssertEqual(unicodeHits, [frameID])
        XCTAssertEqual(asciiHits, [])
    }

    func testLiteralFallbackPreservesPunctuationAndOriginalUnicodeCase() async throws {
        let cache = TextCache(directory: directory)
        let punctuation = UUID()
        let cyrillicSubstring = UUID()
        let mixedScript = UUID()
        await cache.setText("status ... ready", for: punctuation)
        await cache.setText("xxПривет", for: cyrillicSubstring)
        await cache.setText("新mac版", for: mixedScript)

        let punctuationHits = try await cache.searchFrameIDs(matching: "...")
        let cyrillicHits = try await cache.searchFrameIDs(matching: "Привет")
        let mixedScriptHits = try await cache.searchFrameIDs(matching: "Mac版")
        XCTAssertEqual(punctuationHits, [punctuation])
        XCTAssertEqual(cyrillicHits, [cyrillicSubstring])
        XCTAssertEqual(mixedScriptHits, [mixedScript])
    }

    func testNonASCIIPunctuationDoesNotTriggerSubstringScan() async throws {
        let cache = TextCache(directory: directory)
        let frameID = UUID()
        await cache.setText("don’t pay price €5", for: frameID)
        await cache.setText("different text", for: UUID())

        let apostropheHits = try await cache.searchFrameIDs(matching: "don’t")
        let currencyHits = try await cache.searchFrameIDs(matching: "price €5")
        let scansBeforeUnicodeToken = await cache.substringSearchCountForTesting()
        XCTAssertEqual(apostropheHits, [frameID])
        XCTAssertEqual(currencyHits, [frameID])
        XCTAssertEqual(scansBeforeUnicodeToken, 0)

        _ = try await cache.searchFrameIDs(matching: "京都")
        let scansAfterUnicodeToken = await cache.substringSearchCountForTesting()
        XCTAssertEqual(scansAfterUnicodeToken, 1)
    }

    /// The substring scan skips rows with a byte-level prefilter. Seeded
    /// texts mix each token's case, normalization and folding variants with
    /// hostile neighbours; every row Foundation matches must still be found.
    func testUnicodeSubstringPrefilterKeepsEveryFoundationMatch() async throws {
        let cache = TextCache(directory: directory)
        let tokens = [
            "café", "CAFE\u{301}", "straße", "STRASSE", "ẞ", "İstanbul", "ı", "ΟΔΟΣ", "ς", "\u{212A}",
            "ſ", "ﬁnd", "ﬃ", "ﬓ", "մն", "１２３", "한국", "\u{1112}\u{1161}\u{11AB}", "京都", "𠮷",
            "Привет", "ᲀ", "ǅ", "ŉ", "ΐ", "ᾳ", "\u{212B}", "\u{2126}", "हिंदी", "\u{345}", "Ꭰ", "\u{13F8}",
        ]
        let neighbours = ["", "x", "S", "ss", "é", "\u{301}", "ß", "İ", "ﬁ", "京", "а", "😀", "\u{200D}", "ǉ", "ι"]
        func variants(_ token: String) -> [String] {
            [token, token.lowercased(), token.uppercased(), token.decomposedStringWithCanonicalMapping,
             token.precomposedStringWithCompatibilityMapping, token.folding(options: .caseInsensitive, locale: nil)]
        }
        var rng = SeededGenerator(seed: 0x10_A5C1)
        var texts: [UUID: String] = [:]
        for index in 0..<400 {
            let parts = (0..<Int(rng.next() % 3) + 1).map { _ in
                let variant = variants(tokens[Int(rng.next() % UInt64(tokens.count))])
                return variant[Int(rng.next() % UInt64(variant.count))]
            }
            let text = parts.map { neighbours[Int(rng.next() % UInt64(neighbours.count))] + $0 }.joined()
                + neighbours[Int(rng.next() % UInt64(neighbours.count))]
            let id = UUID()
            texts[id] = text
            await cache.setText(text, for: id, timestamp: Date(timeIntervalSince1970: Double(index)))
        }

        var foundationMatches = 0
        for token in tokens.flatMap(variants) where !token.allSatisfy(\.isASCII) {
            let hits = try await cache.searchFrameIDs(matching: token)
            for (id, text) in texts where text.range(of: token, options: .caseInsensitive) != nil {
                foundationMatches += 1
                XCTAssertTrue(hits.contains(id), "token=\(token.debugDescription) text=\(text.debugDescription)")
            }
        }
        XCTAssertGreaterThan(foundationMatches, 1_000, "The corpus must exercise many real matches")
    }

    /// Direct prefilter checks: through searchFrameIDs an FTS prefix hit can
    /// hide a row the prefilter wrongly rejected. Each pass case has a reject
    /// control so a filter that always passes fails too.
    func testUnicodeSubstringPrefilterEdgeCases() {
        func mayMatch(_ token: String, _ bytes: [UInt8]) -> Bool {
            (bytes + [0]).withUnsafeBufferPointer { UnicodeContainsPrefilter(token: token).mayMatch($0.baseAddress!) }
        }
        func mayMatch(_ token: String, _ text: String) -> Bool { mayMatch(token, Array(text.utf8)) }

        // Expanding folds: ﬓ folds to մն and ß to ss.
        XCTAssertTrue(mayMatch("ՄՆ", "xﬓy"))
        XCTAssertTrue(mayMatch("STRASSE", "straße"))
        XCTAssertFalse(mayMatch("ՄՆ", "xmny"))

        // Malformed UTF-8 is left to Foundation, which repairs it.
        XCTAssertTrue(mayMatch("é", [0x78, 0xC3, 0x28, 0x79]))       // bad continuation
        XCTAssertTrue(mayMatch("é", [0x78, 0xF0, 0x9F]))             // truncated at the end
        XCTAssertTrue(mayMatch("é", [0x78, 0xED, 0xA0, 0x80]))       // encoded surrogate
        XCTAssertFalse(mayMatch("é", [0x78, 0x28, 0x79]))

        // 62 Characters fit the filter; a longer token is filtered on its
        // first 62 and Foundation checks the rest.
        let ideographs = (0..<63).map { Character(Unicode.Scalar(0x4E00 + $0)!) }
        let token62 = String(ideographs.prefix(62))
        let token63 = String(ideographs)
        XCTAssertTrue(mayMatch(token62, "x" + token62 + "y"))
        XCTAssertFalse(mayMatch(token62, String(ideographs.prefix(61)) + "y" + String(ideographs[61])))
        XCTAssertTrue(mayMatch(token63, "x" + token62 + "y"))
        XCTAssertNil(("x" + token62 + "y").range(of: token63, options: .caseInsensitive))
        XCTAssertFalse(mayMatch(token63, String(ideographs.prefix(61)) + "y" + String(ideographs[61...])))
    }

    func testSymlinkedDatabaseIsRejectedWithoutTouchingExternalFile() async throws {
        let externalURL = try symlinkTextCache(at: databaseURL)
        defer { try? FileManager.default.removeItem(at: externalURL) }

        let cache = TextCache(directory: directory)
        await cache.setText("should not persist", for: UUID())

        XCTAssertEqual(try Data(contentsOf: externalURL), Data("external text cache sentinel".utf8))
        let count = await cache.count
        XCTAssertEqual(count, 0)
    }

    func testPruneKeepsOnlyValidFrameIDs() async throws {
        let cache = TextCache(directory: directory)
        let keep = UUID()
        let drop = UUID()
        await cache.setText("keep me", for: keep)
        await cache.setText("drop me", for: drop)

        await cache.prune(keepingFrameIDs: [keep])

        let keptHasText = await cache.hasCachedText(for: keep)
        let droppedHasText = await cache.hasCachedText(for: drop)
        XCTAssertTrue(keptHasText)
        XCTAssertFalse(droppedHasText)
        let staleHits = try await cache.searchFrameIDs(matching: "drop")
        XCTAssertTrue(staleHits.isEmpty)
    }

    func testClearEmptiesTextSearchAndLayouts() async throws {
        let cache = TextCache(directory: directory)
        let frameID = UUID()
        let marker = "something zqxclearedmarker4815"
        await cache.setText(marker, for: frameID)
        await cache.setSearchLayout(makeLayout(), for: frameID)

        try await cache.clear()

        // Cleared text must not survive in SQLite free pages or the WAL.
        for suffix in ["", "-wal"] {
            let url = directory.appendingPathComponent("text_cache.sqlite\(suffix)")
            guard let bytes = try? Data(contentsOf: url) else { continue }
            XCTAssertNil(
                bytes.range(of: Data("zqxclearedmarker4815".utf8)),
                "Cleared OCR text remains in text_cache.sqlite\(suffix)"
            )
        }
        let count = await cache.count
        XCTAssertEqual(count, 0)
        let hits = try await cache.searchFrameIDs(matching: "something")
        XCTAssertTrue(hits.isEmpty)
        let layout = await cache.getSearchLayout(for: frameID)
        XCTAssertNil(layout)
    }

    /// Another process, such as the local MCP server, can still be reading
    /// when history is cleared. The clear then cannot empty the WAL, and the
    /// cleared text stays on disk until a later attempt gets through.
    func testClearBlockedByAReaderIsRetriedUntilNoClearedTextIsOnDisk() async throws {
        let marker = "zqxheldmarker2718"
        let pendingStep = "SELECT step FROM pending_cleanup;"
        let cache = TextCache(directory: directory)
        for index in 0..<20 {
            await cache.setText("\(marker) row \(index)", for: UUID())
        }
        await cache.setSearchLayout(makeLayout(), for: UUID())

        // Held for longer than the two seconds the cache waits for readers.
        let reader = try HeldSQLiteReader(databaseURL: databaseURL, sql: "SELECT text FROM frame_text;")
        try await cache.clear()

        let count = await cache.count
        XCTAssertEqual(count, 0)
        // The rewrite got through; only the truncation is outstanding.
        XCTAssertEqual(try SQLiteStoreFiles.text(pendingStep, databaseURL: databaseURL), "truncate")
        XCTAssertFalse(SQLiteStoreFiles.filesContaining(marker, databaseURL: databaseURL).isEmpty)

        // A periodic retry while the reader is still there leaves the request in place.
        await cache.finishPendingCleanup(lockWaitMilliseconds: 250)
        XCTAssertEqual(try SQLiteStoreFiles.text(pendingStep, databaseURL: databaseURL), "truncate")

        reader.release()
        // The reader going away removes nothing by itself, here or after a restart.
        XCTAssertFalse(SQLiteStoreFiles.filesContaining(marker, databaseURL: databaseURL).isEmpty)
        let killedDirectory = try SQLiteStoreFiles.killedAppCopy(of: directory)
        defer { try? FileManager.default.removeItem(at: killedDirectory) }
        let killedDatabaseURL = killedDirectory.appendingPathComponent("text_cache.sqlite")
        XCTAssertFalse(SQLiteStoreFiles.filesContaining(marker, databaseURL: killedDatabaseURL).isEmpty)

        await cache.finishPendingCleanup(lockWaitMilliseconds: 250)
        XCTAssertNil(try SQLiteStoreFiles.text(pendingStep, databaseURL: databaseURL))
        XCTAssertEqual(SQLiteStoreFiles.filesContaining(marker, databaseURL: databaseURL), [])
        XCTAssertEqual(SQLiteStoreFiles.walByteCount(databaseURL: databaseURL), 0)

        // The cache still takes and finds new text, and with nothing pending
        // a retry leaves the log alone.
        let freshID = UUID()
        await cache.setText("fresh words after cleanup", for: freshID)
        let hits = try await cache.searchFrameIDs(matching: "fresh")
        XCTAssertEqual(hits, [freshID])
        let logBytes = SQLiteStoreFiles.walByteCount(databaseURL: databaseURL)
        XCTAssertGreaterThan(logBytes, 0)
        await cache.finishPendingCleanup()
        XCTAssertEqual(SQLiteStoreFiles.walByteCount(databaseURL: databaseURL), logBytes)

        // A clear that nothing blocks leaves no request behind.
        try await cache.clear()
        XCTAssertNil(try SQLiteStoreFiles.text(pendingStep, databaseURL: databaseURL))
        XCTAssertEqual(SQLiteStoreFiles.walByteCount(databaseURL: databaseURL), 0)

        // Restart: the next launch finishes the cleanup the killed app left.
        let reopened = TextCache(directory: killedDirectory)
        var waits = 0
        while try SQLiteStoreFiles.text(pendingStep, databaseURL: killedDatabaseURL) != nil, waits < 100 {
            try await Task.sleep(for: .milliseconds(50))
            waits += 1
        }
        XCTAssertNil(try SQLiteStoreFiles.text(pendingStep, databaseURL: killedDatabaseURL))
        XCTAssertEqual(SQLiteStoreFiles.filesContaining(marker, databaseURL: killedDatabaseURL), [])
        let reopenedID = UUID()
        await reopened.setText("fresh words after restart", for: reopenedID)
        let reopenedHits = try await reopened.searchFrameIDs(matching: "restart")
        XCTAssertEqual(reopenedHits, [reopenedID])
    }

    func testClearFailureIsReportedAndLaterRetryIsVerified() async throws {
        final class FailureState: @unchecked Sendable {
            private let lock = NSLock()
            nonisolated(unsafe) private var shouldFail = true

            nonisolated func failOnce() throws {
                lock.lock()
                defer { lock.unlock() }
                if shouldFail {
                    shouldFail = false
                    throw TextCacheError.sqlite("Injected OCR clear failure")
                }
            }
        }

        let state = FailureState()
        let cache = TextCache(directory: directory, clearHook: state.failOnce)
        let frameID = UUID()
        await cache.setText("must eventually disappear", for: frameID)
        await cache.setSearchLayout(makeLayout(), for: frameID)

        do {
            try await cache.clear()
            XCTFail("Expected the first clear to report its failure")
        } catch TextCacheError.sqlite(let message, _) {
            XCTAssertTrue(message.contains("Injected OCR clear failure"))
        }
        let countAfterFailure = await cache.count
        XCTAssertEqual(countAfterFailure, 1)

        try await cache.clear()

        let countAfterRetry = await cache.count
        let hitsAfterRetry = try await cache.searchFrameIDs(matching: "eventually")
        let layoutAfterRetry = await cache.getSearchLayout(for: frameID)
        XCTAssertEqual(countAfterRetry, 0)
        XCTAssertTrue(hitsAfterRetry.isEmpty)
        XCTAssertNil(layoutAfterRetry)
    }

    func testTextPersistsAcrossReopen() async throws {
        let frameID = UUID()
        do {
            let cache = TextCache(directory: directory)
            await cache.setText("persisted contents", for: frameID)
        }

        let reopened = TextCache(directory: directory)
        let hits = try await reopened.searchFrameIDs(matching: "persisted")

        XCTAssertEqual(hits, [frameID])
    }

    // MARK: - Unavailable store and recovery

    /// Once the trigger is gone (here a symlinked database swapped back for
    /// the real file), the SAME actor must reopen the store and keep serving
    /// the rows that were indexed before the failure.
    func testSameActorRecoversAfterTriggerRemovedWithRowsIntact() async throws {
        let frameID = UUID()
        do {
            let seed = TextCache(directory: directory)
            await seed.setText("recoverable needle", for: frameID)
        }

        let quarantine = try quarantineTextCacheStore()
        let externalURL = try symlinkTextCache(at: databaseURL)
        defer { try? FileManager.default.removeItem(at: externalURL) }

        let cache = TextCache(directory: directory)
        do {
            _ = try await cache.searchFrameIDs(matching: "needle")
            XCTFail("Search must keep failing while the trigger is present")
        } catch {}

        try FileManager.default.removeItem(at: databaseURL)
        try restoreTextCacheStore(from: quarantine)

        // Just over the actor-local reconnect interval, then a deliberate
        // search retries the open/schema/repair sequence on the same actor.
        try await Task.sleep(for: .milliseconds(1_200))
        let hits = try await cache.searchFrameIDs(matching: "needle")

        XCTAssertEqual(hits, [frameID])
        let count = await cache.count
        XCTAssertEqual(count, 1)
    }

    /// If the cache directory itself cannot be created (a regular file
    /// sits at its path), removing the file must let the SAME actor re-run
    /// the whole directory-create/open/schema/repair sequence and start
    /// accepting and searching new rows.
    func testSameActorRecoversAfterBlockedDirectoryRemoved() async throws {
        let blockedDir = directory.appendingPathComponent("blocked-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("blocker".utf8).write(to: blockedDir)

        let cache = TextCache(directory: blockedDir)
        do {
            _ = try await cache.searchFrameIDs(matching: "needle")
            XCTFail("Search must fail while the directory path is blocked")
        } catch {}

        try FileManager.default.removeItem(at: blockedDir)

        // Just over the actor-local reconnect interval, then a deliberate
        // search re-runs the full open sequence on the same actor.
        try await Task.sleep(for: .milliseconds(1_200))
        let recovered = try await cache.searchFrameIDs(matching: "needle")
        XCTAssertEqual(recovered, [])

        let frameID = UUID()
        await cache.setText("post-recovery needle", for: frameID)
        let hits = try await cache.searchFrameIDs(matching: "needle")
        XCTAssertEqual(hits, [frameID])

        let unicodeFrameID = UUID()
        await cache.setText("xxCAFÉ 東京都", for: unicodeFrameID)
        let unicodeHits = try await cache.searchFrameIDs(matching: "café 京都")
        XCTAssertEqual(unicodeHits, [unicodeFrameID], "Lazy reconnect must register Unicode matching too")
    }

    /// A store that failed to open must not look like a search with zero
    /// matches, and a persistently broken store gets a bounded number of
    /// reconnect attempts, not one schema/open sequence per search call.
    func testPersistentFailureBoundsReconnectAttempts() async throws {
        let externalURL = try symlinkTextCache(at: databaseURL)
        defer { try? FileManager.default.removeItem(at: externalURL) }
        let cache = TextCache(directory: directory)

        for _ in 0..<5 {
            do {
                _ = try await cache.searchFrameIDs(matching: "x")
                XCTFail("Unavailable store must keep throwing")
            } catch {}
        }

        let attempts = await cache.reconnectAttemptCountForTesting()
        XCTAssertEqual(attempts, 1)
    }

    /// Non-search calls must stay quiet while the store is down; they are
    /// polled per frame and per status refresh and must not each pay for a
    /// reconnect attempt.
    func testNonSearchCallsDoNotTriggerReconnect() async throws {
        let externalURL = try symlinkTextCache(at: databaseURL)
        defer { try? FileManager.default.removeItem(at: externalURL) }
        let cache = TextCache(directory: directory)

        await cache.setText("dropped", for: UUID())
        _ = await cache.hasCachedText(for: UUID())
        _ = await cache.hasCachedRecord(for: UUID())
        _ = await cache.count

        let attempts = await cache.reconnectAttemptCountForTesting()
        XCTAssertEqual(attempts, 0)
    }

    /// Dropping the FTS table makes the MATCH query fail at prepare time
    /// (no such table); that error must
    /// surface instead of being reported as a successful empty (or partial)
    /// search. A true sqlite3_step failure mid-iteration is not
    /// deterministically injectable here — that path is code-reviewed only.
    func testQueryFailureSurfacesAsError() async throws {
        let cache = TextCache(directory: directory)
        let frameID = UUID()
        await cache.setText("hello needle", for: frameID)

        let connection = try openTestDatabase()
        XCTAssertEqual(
            sqlite3_exec(connection, "DROP TABLE frame_text_fts;", nil, nil, nil),
            SQLITE_OK
        )
        sqlite3_close(connection)

        do {
            _ = try await cache.searchFrameIDs(matching: "hello")
            XCTFail("A query failure must surface, not return empty")
        } catch let error as TextCacheError {
            XCTAssertEqual(error.sqliteResultCode, SQLITE_ERROR)
        }
    }

    /// For unsegmented scripts the substring fallback is still allowed to
    /// answer when the FTS index is missing entries (the source rows
    /// remain, so LIKE matching still finds them).
    func testUnsegmentedFallbackStillAnswersWithMissingFTSIndexEntries() async throws {
        let cache = TextCache(directory: directory)
        let frameID = UUID()
        await cache.setText("東京都庁", for: frameID)

        let connection = try openTestDatabase()
        XCTAssertEqual(
            sqlite3_exec(connection, "DELETE FROM frame_text_fts;", nil, nil, nil),
            SQLITE_OK
        )
        sqlite3_close(connection)

        let hits = try await cache.searchFrameIDs(matching: "京都")

        XCTAssertEqual(hits, [frameID])
    }

    private var databaseURL: URL {
        directory.appendingPathComponent("text_cache.sqlite")
    }

    /// Opens the test store directly so a test can seed or damage rows.
    private func openTestDatabase(flags: Int32 = SQLITE_OPEN_READWRITE) throws -> OpaquePointer {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &connection, flags, nil) == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw TextCacheError.sqlite("Failed to open test text cache")
        }
        sqlite3_busy_timeout(connection, 2_000)
        return connection
    }

    private func symlinkTextCache(at databaseURL: URL) throws -> URL {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let externalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("TextCacheExternal-\(UUID().uuidString).sqlite")
        try Data("external text cache sentinel".utf8).write(to: externalURL)
        try FileManager.default.createSymbolicLink(at: databaseURL, withDestinationURL: externalURL)
        return externalURL
    }

    /// Moves the real database plus any WAL/SHM sidecars aside so a symlink
    /// can sit at the expected path; `restoreTextCacheStore` puts them back.
    private func quarantineTextCacheStore() throws -> URL {
        let quarantine = directory
            .appendingPathComponent("quarantine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: true)
        for url in [
            databaseURL,
            URL(fileURLWithPath: databaseURL.path + "-wal"),
            URL(fileURLWithPath: databaseURL.path + "-shm")
        ] {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            try FileManager.default.moveItem(at: url, to: quarantine.appendingPathComponent(url.lastPathComponent))
        }
        return quarantine
    }

    private func restoreTextCacheStore(from quarantine: URL) throws {
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: quarantine.path) else {
            return
        }
        for name in contents {
            try FileManager.default.moveItem(
                at: quarantine.appendingPathComponent(name),
                to: quarantine.deletingLastPathComponent().appendingPathComponent(name)
            )
        }
        try FileManager.default.removeItem(at: quarantine)
    }

    private func makeLayout() -> SearchTextLayout {
        SearchTextLayout(
            lines: [
                SearchTextLine(
                    text: "Menu bar",
                    rect: CGRect(x: 0.1, y: 0.5, width: 0.3, height: 0.1),
                    words: [
                        SearchTextWord(text: "Menu", rect: CGRect(x: 0.1, y: 0.5, width: 0.14, height: 0.1)),
                        SearchTextWord(text: "bar", rect: CGRect(x: 0.26, y: 0.5, width: 0.1, height: 0.1))
                    ]
                )
            ]
        )
    }

    private func cachedTimestamps(for frameID: UUID) throws -> (text: Double, layout: Double) {
        let connection = try openTestDatabase(flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(connection) }

        var statement: OpaquePointer?
        let sql =
            """
            SELECT frame_text.timestamp, frame_search_layout.updated_at
            FROM frame_text
            JOIN frame_search_layout ON frame_search_layout.frame_id = frame_text.frame_id
            WHERE frame_text.frame_id = ?;
            """
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw TextCacheError.sqlite("Failed to prepare timestamp query")
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, frameID.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw TextCacheError.sqlite("Missing timestamp rows")
        }
        return (sqlite3_column_double(statement, 0), sqlite3_column_double(statement, 1))
    }
}

private actor SearchStartGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}
