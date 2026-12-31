//
//  TextCache.swift
//  JustNow
//

import Foundation
import SQLite3
import os.log

enum TextCacheError: LocalizedError {
    case sqlite(String, code: Int32? = nil)

    var errorDescription: String? {
        switch self {
        case .sqlite(let message, _): message
        }
    }

    var sqliteResultCode: Int32? {
        switch self {
        case .sqlite(_, let code): code
        }
    }
}

typealias TextCacheClearHook = @Sendable () throws -> Void

/// Shared with SQLite's synchronous progress callback so cancellation can
/// interrupt a long-running statement while the actor is busy stepping it.
nonisolated private final class TextCacheQueryCancellationState: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    let onProgress: (@Sendable () -> Void)?

    init(onProgress: (@Sendable () -> Void)? = nil) {
        self.onProgress = onProgress
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

nonisolated private func textCacheProgressHandler(_ context: UnsafeMutableRawPointer?) -> Int32 {
    guard let context else { return 0 }
    let state = Unmanaged<TextCacheQueryCancellationState>.fromOpaque(context).takeUnretainedValue()
    state.onProgress?()
    return state.isCancelled() ? 1 : 0
}

/// SQLite's built-in lower() only folds ASCII. Keep Unicode matching aligned
/// with Foundation without changing the stored OCR text or FTS tokenizer.
nonisolated private func textCacheUnicodeContains(
    _ context: OpaquePointer?,
    _ argumentCount: Int32,
    _ arguments: UnsafeMutablePointer<OpaquePointer?>?
) {
    guard argumentCount == 2, let arguments,
          let text = sqlite3_value_text(arguments[0]),
          let token = sqlite3_value_text(arguments[1]) else {
        sqlite3_result_int(context, 0)
        return
    }
    // The token is constant for a statement, so SQLite keeps its prefilter
    // as auxiliary data for every row.
    let prefilter: UnicodeContainsPrefilter
    if let cached = sqlite3_get_auxdata(context, 1) {
        prefilter = Unmanaged<UnicodeContainsPrefilter>.fromOpaque(cached).takeUnretainedValue()
    } else {
        prefilter = UnicodeContainsPrefilter(token: String(cString: token))
        sqlite3_set_auxdata(context, 1, Unmanaged.passRetained(prefilter).toOpaque()) {
            Unmanaged<UnicodeContainsPrefilter>.fromOpaque($0!).release()
        }
    }
    guard prefilter.mayMatch(text) else {
        sqlite3_result_int(context, 0)
        return
    }
    let contains = String(cString: text).range(of: prefilter.token, options: .caseInsensitive) != nil
    sqlite3_result_int(context, contains ? 1 : 0)
}

/// Caches OCR-extracted text for frames to speed up subsequent searches
actor TextCache {
    nonisolated private static let logger = Logger(subsystem: "sg.tk.JustNow", category: "TextCache")
    /// Returns a row while a clear's cleanup is pending; see `finishPendingCleanup`.
    nonisolated static let pendingCleanupQuery = "SELECT 1 FROM pending_cleanup;"
    private let databaseURL: URL
    private let legacyCacheURL: URL
    private let clearHook: TextCacheClearHook?
    private var db: OpaquePointer?
    /// Diagnostic seam counting attempted SQLite write transactions. Reads do
    /// not affect it, so tests can prove capture stayed off the OCR database.
    private var mutationTransactionCount = 0
    /// Diagnostic seam counting lazy reconnect attempts after a failed open.
    private var reconnectAttemptCount = 0
    /// Monotonic uptime of the last reconnect attempt (wall-clock Date could
    /// roll back and suppress retries for hours).
    private var lastReconnectAttempt: TimeInterval?
    /// FTS rowid → frame ID, so a search reads only the FTS index. Reading
    /// each hit's `frame_id` column instead loads the page holding its OCR
    /// text, which dominated search time. Entries are recorded after their
    /// write commits; a hit missing from the map is read from SQLite instead.
    private var frameIDsByFTSRowID: [Int64: UUID] = [:]
    private var ftsRowIDsByFrameID: [UUID: Int64] = [:]
    /// `PRAGMA data_version` when the map was loaded. It changes only when
    /// another connection commits, which can move rowids under the map.
    private var ftsMapDataVersion: Int64?
    /// The Faster search setting: whether this store should keep the prefix
    /// index (`frame_text_prefix_fts`). `hasPrefixIndex` is false when the
    /// setting is off or SQLite cannot create the table.
    private var usesPrefixIndex: Bool
    private var hasPrefixIndex = false
    private var prefixIndexBuild: Task<Void, Never>?
    /// A failed verification or a broken index is retried on the next
    /// launch, or when the setting is turned on again, not in a loop.
    private var prefixIndexUnavailable = false
    /// Whether this connection has checked the index against
    /// `frame_text_fts` since it opened. A persisted `complete` is not
    /// trusted until then: an older version's FTS repair renumbers rows
    /// without firing any trigger.
    private var prefixIndexValidated = false

    #if DEBUG
    private var queryProgressHookForTesting: (@Sendable () -> Void)?
    private var beforeSearchSnapshotHookForTesting: (() -> Void)?

    /// Runs once, after the search's data_version check and before its
    /// read snapshot, so a test can commit from another connection there.
    func setBeforeSearchSnapshotHookForTesting(_ hook: (@Sendable () -> Void)?) {
        beforeSearchSnapshotHookForTesting = hook
    }
    private var substringSearchCount = 0
    private var ftsRowIDMissCount = 0
    private var prefixIndexSearchCount = 0
    private var lastPrefixIndexLaunchCheckMilliseconds: Double?
    private var prefixIndexBatchLimit: Int?

    func setQueryProgressHookForTesting(_ hook: (@Sendable () -> Void)?) {
        queryProgressHookForTesting = hook
    }

    func substringSearchCountForTesting() -> Int {
        substringSearchCount
    }

    func ftsRowIDMissCountForTesting() -> Int {
        ftsRowIDMissCount
    }

    func prefixIndexSearchCountForTesting() -> Int {
        prefixIndexSearchCount
    }

    /// Runs or awaits background builds until the prefix index is verified,
    /// a build fails verification, or three attempts pass.
    func waitForPrefixIndexForTesting() async -> Bool {
        for _ in 0..<3 {
            startPrefixIndexBuildIfNeeded()
            await prefixIndexBuild?.value
            if prefixIndexValidated, (try? readPrefixIndexState())??.complete == true { return true }
        }
        return false
    }

    /// Stops builds after this many more batches, as a kill would.
    func setPrefixIndexBatchLimitForTesting(_ limit: Int?) {
        prefixIndexBatchLimit = limit
    }

    func lastPrefixIndexLaunchCheckMillisecondsForTesting() -> Double? {
        lastPrefixIndexLaunchCheckMilliseconds
    }
    #endif

    private static let inClauseChunkSize = 400
    /// Contentless FTS5 copy of `frame_text_fts` with 1- and 2-character
    /// prefix doclists, so the first keystrokes of a search do not merge
    /// every term that starts with them. It shares `frame_text_fts` rowids,
    /// so the rowid map resolves its hits. It is built in the background and
    /// searches use `frame_text_fts` until it is complete and verified.
    /// `frame_text_prefix_state.built_through` is the last `frame_text_fts`
    /// rowid copied: -1 discards and rebuilds, `prefixIndexCopied` means every
    /// row is copied, and `complete` means the copy passed verification.
    private static let prefixIndexCopied = Int64.max
    private static let prefixIndexBatchSize: Int32 = 500
    /// Minimum spacing between lazy reconnect attempts so a persistently
    /// broken store does not retry on every search (including searches
    /// re-triggered by index-status polling).
    private static let reconnectMinimumInterval: TimeInterval = 1
    private static let busyTimeoutMilliseconds: Int32 = 2000
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// `directory` is injectable so tests can run against a temporary
    /// location instead of the live Application Support store.
    /// `usesPrefixIndex: false` drops the prefix index and its triggers from
    /// an existing store and reclaims their space.
    init(directory: URL? = nil, clearHook: TextCacheClearHook? = nil, usesPrefixIndex: Bool = false) {
        let appDir = directory ?? PrivateStorageProtection.defaultStorageDirectory
        self.databaseURL = appDir.appendingPathComponent("text_cache.sqlite")
        self.legacyCacheURL = appDir.appendingPathComponent("text_cache.json")
        self.clearHook = clearHook
        self.usesPrefixIndex = usesPrefixIndex

        do {
            let connection = try Self.openStore(at: databaseURL, usesPrefixIndex: usesPrefixIndex)
            db = connection
            hasPrefixIndex = usesPrefixIndex && Self.prefixIndexExists(on: connection)
            Self.logger.info("Text cache ready with \(Self.countRows(in: connection)) entries")

            Task(priority: .utility) { [weak self] in
                await self?.finishOpening()
            }
        } catch {
            // Init failure must not crash or block capture startup: the actor
            // still constructs with db == nil and search is simply unavailable
            // until a deliberate search retries the open lazily.
            Self.logger.error("Failed to initialise text cache: \(String(describing: error))")
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    func getSearchLayout(for frameID: UUID) -> SearchTextLayout? {
        try? withPreparedStatement(
            "SELECT layout_json FROM frame_search_layout WHERE frame_id = ? LIMIT 1;"
        ) { statement in
            guard bindFrameID(frameID, to: statement),
                  sqlite3_step(statement) == SQLITE_ROW,
                  let cText = sqlite3_column_text(statement, 0) else {
                return nil
            }

            let json = String(cString: cText)
            guard let data = json.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(SearchTextLayout.self, from: data)
        }
    }

    /// Cache extracted text for a frame
    func setText(_ text: String, for frameID: UUID, timestamp: Date = Date()) {
        do {
            var ftsRowID: Int64 = 0
            try withDataTransaction {
                let prefixState = try readPrefixIndexState()
                // `frame_id` is unindexed in the FTS table, so deleting an
                // absent entry scans the entire index. The primary table is
                // authoritative: startup repair removes FTS drift, and all
                // normal mutations update both tables in this transaction.
                let hadPriorText = try withPreparedStatement(
                    "SELECT 1 FROM frame_text WHERE frame_id = ? LIMIT 1;"
                ) { statement in
                    guard bindFrameID(frameID, to: statement) else {
                        throw sqliteError(message: "Failed to check existing OCR text")
                    }

                    switch sqlite3_step(statement) {
                    case SQLITE_ROW:
                        return true
                    case SQLITE_DONE:
                        return false
                    default:
                        throw sqliteError(message: "Failed to check existing OCR text")
                    }
                }

                try withPreparedStatement(
                    """
                    INSERT INTO frame_text (frame_id, timestamp, text)
                    VALUES (?, ?, ?)
                    ON CONFLICT(frame_id) DO UPDATE SET
                        timestamp = MAX(frame_text.timestamp, excluded.timestamp),
                        text = excluded.text;
                    """
                ) { upsert in
                    guard bindFrameID(frameID, to: upsert, index: 1),
                          bindDouble(timestamp.timeIntervalSince1970, to: upsert, index: 2),
                          bindText(text, to: upsert, index: 3),
                          sqlite3_step(upsert) == SQLITE_DONE else {
                        throw sqliteError(message: "Failed to upsert OCR text")
                    }
                }

                let priorRowIDs = hadPriorText && prefixState != nil ? try ftsRowIDs(for: [frameID]) : []
                if hadPriorText {
                    try withPreparedStatement("DELETE FROM frame_text_fts WHERE frame_id = ?;") { deleteFTS in
                        guard bindFrameID(frameID, to: deleteFTS),
                              sqlite3_step(deleteFTS) == SQLITE_DONE else {
                            throw sqliteError(message: "Failed to delete prior FTS entry")
                        }
                    }
                }

                try withPreparedStatement("INSERT INTO frame_text_fts(frame_id, text) VALUES (?, ?);") { insertFTS in
                    guard bindFrameID(frameID, to: insertFTS, index: 1),
                          bindText(text, to: insertFTS, index: 2),
                          sqlite3_step(insertFTS) == SQLITE_DONE else {
                        throw sqliteError(message: "Failed to insert FTS row")
                    }
                    ftsRowID = sqlite3_last_insert_rowid(db)
                }

                if var prefixState {
                    let removed = priorRowIDs.filter { prefixState.covers($0.rowID) }
                    try deletePrefixIndexRows(removed.map(\.rowID))
                    for row in removed {
                        prefixState.fingerprint &-= Self.prefixRowDigest(row.rowID, frameKey: row.frameKey.utf8)
                    }
                    if prefixState.covers(ftsRowID) {
                        try insertPrefixIndexRow(ftsRowID, text: text)
                        prefixState.fingerprint &+= Self.prefixRowDigest(ftsRowID, frameKey: frameID.uuidString.utf8)
                    }
                    // Undoes the staleness trigger fired by this write.
                    try writePrefixIndexState(prefixState)
                }
            }
            recordFTSRow(ftsRowID, for: frameID)
        } catch {
            Self.logger.error("Failed to cache OCR text: \(error.localizedDescription)")
        }
    }

    /// Advances search recency for an already-indexed physical asset without
    /// re-running OCR or rewriting its FTS content.
    func updateTimestamp(for frameID: UUID, timestamp: Date) {
        guard hasCachedRecord(for: frameID) else { return }
        updateTimestamps([frameID: timestamp])
    }

    /// Advances search recency for many assets in one transaction, as launch
    /// does for every durable frame. Rows that are missing or already at least
    /// as recent are left untouched, so a launch that observed nothing new
    /// writes no pages.
    func updateTimestamps(_ timestamps: [UUID: Date]) {
        guard !timestamps.isEmpty else { return }
        do {
            try withTransaction {
                try withPreparedStatement(
                    "UPDATE frame_text SET timestamp = ?1 WHERE frame_id = ?2 AND timestamp < ?1;"
                ) { textUpdate in
                    try withPreparedStatement(
                        "UPDATE frame_search_layout SET updated_at = ?1 WHERE frame_id = ?2 AND updated_at < ?1;"
                    ) { layoutUpdate in
                        for (frameID, timestamp) in timestamps {
                            for statement in [textUpdate, layoutUpdate] {
                                reset(statement)
                                guard bindDouble(timestamp.timeIntervalSince1970, to: statement, index: 1),
                                      bindFrameID(frameID, to: statement, index: 2),
                                      sqlite3_step(statement) == SQLITE_DONE else {
                                    throw sqliteError(message: "Failed to update OCR cache timestamp")
                                }
                            }
                        }
                    }
                }
            }
        } catch {
            Self.logger.error("Failed to update OCR cache timestamp: \(error.localizedDescription)")
        }
    }

    func setSearchLayout(_ layout: SearchTextLayout, for frameID: UUID, timestamp: Date = Date()) {
        do {
            let data = try JSONEncoder().encode(layout)
            guard let json = String(data: data, encoding: .utf8) else {
                throw sqliteError(message: "Failed to encode search layout JSON")
            }

            try withTransaction {
                try withPreparedStatement(
                    """
                    INSERT INTO frame_search_layout (frame_id, updated_at, layout_json)
                    VALUES (?, ?, ?)
                    ON CONFLICT(frame_id) DO UPDATE SET
                        updated_at = MAX(frame_search_layout.updated_at, excluded.updated_at),
                        layout_json = excluded.layout_json;
                    """
                ) { upsert in
                    guard bindFrameID(frameID, to: upsert, index: 1),
                          bindDouble(timestamp.timeIntervalSince1970, to: upsert, index: 2),
                          bindText(json, to: upsert, index: 3),
                          sqlite3_step(upsert) == SQLITE_DONE else {
                        throw sqliteError(message: "Failed to upsert search layout")
                    }
                }
            }
        } catch {
            Self.logger.error("Failed to cache search layout: \(error.localizedDescription)")
        }
    }

    func removeText(for frameID: UUID) {
        removeText(forFrameIDs: [frameID])
    }

    /// Deletes OCR text, FTS content, and cached layouts for known physical
    /// assets. Unlike `prune(keepingFrameIDs:)`, an empty remaining history is
    /// a valid caller state here.
    func removeText(forFrameIDs frameIDs: Set<UUID>) {
        guard !frameIDs.isEmpty else { return }
        do {
            try delete(frameIDs: Array(frameIDs))
        } catch {
            Self.logger.error("Failed to remove OCR text: \(error.localizedDescription)")
        }
    }

    /// Check if a frame has cached text
    func hasCachedText(for frameID: UUID) -> Bool {
        (try? withPreparedStatement("SELECT 1 FROM frame_text WHERE frame_id = ? LIMIT 1;") { statement in
            guard bindFrameID(frameID, to: statement) else {
                return false
            }

            return sqlite3_step(statement) == SQLITE_ROW
        }) ?? false
    }

    /// Read-only existence check for either cache representation. Repository
    /// checkpoints use it to avoid opening an empty write transaction when a
    /// newly durable frame has not been indexed yet.
    func hasCachedRecord(for frameID: UUID) -> Bool {
        (try? withPreparedStatement(
            """
            SELECT 1 FROM frame_text WHERE frame_id = ?
            UNION ALL
            SELECT 1 FROM frame_search_layout WHERE frame_id = ?
            LIMIT 1;
            """
        ) { statement in
            guard bindFrameID(frameID, to: statement, index: 1),
                  bindFrameID(frameID, to: statement, index: 2) else {
                return false
            }
            return sqlite3_step(statement) == SQLITE_ROW
        }) ?? false
    }

    /// Queries with a non-ASCII token, or without any FTS token, scan the
    /// text of every cached frame; all other queries are answered by the index.
    nonisolated static func requiresTextScan(_ query: String) -> Bool {
        SearchQueryTokeniser.tokens(from: query).isEmpty
            || query.components(separatedBy: CharacterSet.alphanumerics.inverted)
                .contains { !$0.isEmpty && !$0.allSatisfy(\.isASCII) }
    }

    /// Search indexed OCR text and return every matching frame ID, unordered:
    /// callers project matches onto their own timeline order and scope.
    /// `since` keeps only frames whose cached recency is at or after it.
    /// Throws when the store is unavailable or a query fails; a genuine empty
    /// match is a successful empty result, never an error.
    func searchFrameIDs(matching query: String, since: Date? = nil) async throws -> Set<UUID> {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        try Task.checkCancellation()

        let matchQuery = ftsQuery(from: query)
        let originalTokens = query
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        // A repeated token adds nothing to the AND but would build another
        // prefilter (512 KB mask table) for the statement. Compare bytes, not
        // String equality, so canonically equivalent spellings stay separate.
        var seenLiteralTokens = Set<[UInt8]>()
        let literalTokens = originalTokens.filter {
            !$0.allSatisfy(\.isASCII) && seenLiteralTokens.insert(Array($0.utf8)).inserted
        }
        let asciiMatchQuery = ftsQuery(from: originalTokens.filter { $0.allSatisfy(\.isASCII) }.joined(separator: " "))

        try reconnectIfNeeded()
        guard db != nil else {
            throw sqliteError(message: "Text cache database is unavailable")
        }
        if ftsMapDataVersion == nil {
            // A search can run before the background open has loaded the
            // map. Hits resolve through the map only once it is loaded, so
            // load it now rather than look up every hit in SQLite.
            loadFTSFrameIDs()
        } else if let mapVersion = ftsMapDataVersion, (try? dataVersion()) != mapVersion {
            // Another connection committed since the map was loaded. It may
            // also have renumbered rows under the index, so searches use
            // `frame_text_fts` until the index is checked again.
            loadFTSFrameIDs()
            prefixIndexValidated = false
            startPrefixIndexBuildIfNeeded()
        }

        #if DEBUG
        let cancellation = TextCacheQueryCancellationState(onProgress: queryProgressHookForTesting)
        #else
        let cancellation = TextCacheQueryCancellationState()
        #endif
        do {
            return try await withTaskCancellationHandler(operation: {
                try withQueryCancellation(cancellation) {
                    try searchFrameIDs(
                        query: query,
                        matchQuery: matchQuery,
                        includesSubstringFallback: Self.requiresTextScan(query),
                        literalTokens: literalTokens,
                        asciiMatchQuery: asciiMatchQuery,
                        sinceEpoch: since?.timeIntervalSince1970
                    )
                }
            }, onCancel: {
                cancellation.cancel()
            })
        } catch where cancellation.isCancelled() || Task.isCancelled {
            throw CancellationError()
        }
    }

    /// Remove cached text for frames that no longer exist
    func prune(keepingFrameIDs validIDs: Set<UUID>) {
        // An empty valid set is almost always an upstream failure (e.g. a
        // quarantined manifest), not a request to wipe the whole index —
        // wholesale wipes must go through `clear()`. Stale entries merely
        // linger until the next prune with a non-empty set.
        guard !validIDs.isEmpty else { return }

        do {
            let allIDs = try allCachedFrameIDs()
            let staleIDs = allIDs.filter { !validIDs.contains($0) }
            guard !staleIDs.isEmpty else { return }

            try delete(frameIDs: staleIDs)
            Self.logger.info("Pruned \(staleIDs.count) stale OCR cache entries")
        } catch {
            Self.logger.error("Failed to prune OCR cache: \(error.localizedDescription)")
        }
    }

    /// Clear all cached text
    func clear() throws {
        try clearHook?()
        try withDataTransaction {
            try execute("DELETE FROM frame_search_layout;")
            try execute("DELETE FROM frame_text_fts;")
            // FTS5 deletes only add tombstones; the old index segments keep
            // every token until the index is rebuilt.
            try execute("INSERT INTO frame_text_fts(frame_text_fts) VALUES('rebuild');")
            try execute("DELETE FROM frame_text;")
            // Recorded with the delete, so a kill before the cleanup below
            // still leaves the request for the next launch.
            try execute(
                """
                INSERT INTO pending_cleanup (id, step) VALUES (1, 'vacuum')
                ON CONFLICT(id) DO UPDATE SET step = excluded.step;
                """
            )
            if hasPrefixIndex {
                try execute("INSERT INTO frame_text_prefix_fts(frame_text_prefix_fts) VALUES('delete-all');")
                try writePrefixIndexState(PrefixIndexState(builtThrough: Self.prefixIndexCopied, complete: true, fingerprint: 0))
            }
        }
        // An emptied index matches the emptied FTS table.
        prefixIndexValidated = hasPrefixIndex
        frameIDsByFTSRowID = [:]
        ftsRowIDsByFrameID = [:]
        let clearedTables = ["frame_search_layout", "frame_text_fts", "frame_text"]
            + (hasPrefixIndex ? ["frame_text_prefix_fts"] : [])
        let remainingRows = try clearedTables.reduce(0) {
            partialResult, table in
            try partialResult + withPreparedStatement("SELECT COUNT(*) FROM \(table);") { statement in
                guard sqlite3_step(statement) == SQLITE_ROW else {
                    throw sqliteError(message: "Failed to verify OCR cache clear")
                }
                return Int(sqlite3_column_int64(statement, 0))
            }
        }
        guard remainingRows == 0 else {
            throw TextCacheError.sqlite(
                "OCR cache clear verification found \(remainingRows) remaining row(s)"
            )
        }
        // The clear has committed, so a cleanup that cannot finish now does
        // not fail it; it stays pending and is retried.
        finishPendingCleanup()
    }

    /// Finishes what a clear owes the disk. Deleted rows stay readable in
    /// free pages and the WAL until the file is rewritten and the log is
    /// truncated, and another process reading the database can hold the
    /// truncation off for longer than this connection waits. The request
    /// therefore stays in `pending_cleanup` until both steps have succeeded,
    /// and is retried on the maintenance tick, at quit and at the next open.
    /// Only the outstanding step runs: once the rewrite is done, a retry is
    /// one checkpoint. Does nothing when no cleanup is pending.
    ///
    /// `lockWaitMilliseconds` replaces the connection's wait for readers for
    /// this attempt, so a periodic retry does not stall OCR writes and search.
    func finishPendingCleanup(lockWaitMilliseconds: Int32? = nil) {
        guard let db, let step = pendingCleanupStep() else { return }
        if let lockWaitMilliseconds {
            sqlite3_busy_timeout(db, lockWaitMilliseconds)
        }
        defer {
            if lockWaitMilliseconds != nil {
                sqlite3_busy_timeout(db, Self.busyTimeoutMilliseconds)
            }
        }
        // A periodic retry that finds the reader still there is not news.
        let logsFailure = lockWaitMilliseconds == nil
        var rewritten = step == "truncate"
        if !rewritten {
            do {
                try execute("VACUUM;")
                try execute("UPDATE pending_cleanup SET step = 'truncate';")
                rewritten = true
            } catch {
                if logsFailure {
                    Self.logger.error("OCR cache VACUUM after clear failed: \(error.localizedDescription)")
                }
            }
        }
        // Truncating the log is worth doing even when the rewrite failed.
        do {
            try checkpointTruncate()
            guard rewritten else { return }
            try execute("DELETE FROM pending_cleanup;")
            // Removing the request is the only thing in the log now.
            try? checkpointTruncate()
        } catch {
            if logsFailure {
                Self.logger.error("OCR cache WAL truncation after clear failed: \(error.localizedDescription)")
            }
        }
    }

    private func pendingCleanupStep() -> String? {
        try? withPreparedStatement("SELECT step FROM pending_cleanup;") { statement in
            guard sqlite3_step(statement) == SQLITE_ROW, let step = sqlite3_column_text(statement, 0) else {
                return nil
            }
            return String(cString: step)
        }
    }

    /// Same success rule as FrameDatabase.checkpoint(): not busy, and every
    /// logged frame checkpointed. sqlite3_exec alone ignores the result row.
    private func checkpointTruncate() throws {
        try withPreparedStatement("PRAGMA wal_checkpoint(TRUNCATE);") { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else {
                throw sqliteError(message: "Failed to checkpoint text cache database")
            }
            let busy = sqlite3_column_int(statement, 0)
            let logFrames = sqlite3_column_int(statement, 1)
            let checkpointedFrames = sqlite3_column_int(statement, 2)
            guard busy == 0, checkpointedFrames >= logFrames else {
                throw TextCacheError.sqlite(
                    "Text cache checkpoint incomplete " +
                        "(busy=\(busy), log=\(logFrames), checkpointed=\(checkpointedFrames))"
                )
            }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw sqliteError(message: "Failed to finish text cache checkpoint")
            }
        }
    }

    var count: Int {
        (try? withPreparedStatement("SELECT COUNT(*) FROM frame_text;") { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
            return Int(sqlite3_column_int64(statement, 0))
        }) ?? 0
    }

    func mutationTransactionCountForTesting() -> Int {
        mutationTransactionCount
    }

    func reconnectAttemptCountForTesting() -> Int {
        reconnectAttemptCount
    }

    /// A failed init leaves `db` nil; a deliberate search retries the same
    /// open/schema/repair sequence once per call, throttled by
    /// `reconnectMinimumInterval` so a persistently broken store does not
    /// retry unboundedly on every search (including searches re-triggered by
    /// index-status polling). Non-search calls such as count/hasCachedText/
    /// setText/hasCachedRecord deliberately do not reconnect: they run on the
    /// capture path where a reconnect attempt per frame would stall writes.
    private func reconnectIfNeeded() throws {
        guard db == nil else { return }
        if let lastReconnectAttempt,
           ProcessInfo.processInfo.systemUptime - lastReconnectAttempt < Self.reconnectMinimumInterval {
            throw sqliteError(message: "Text cache database is unavailable")
        }
        reconnectAttemptCount += 1
        lastReconnectAttempt = ProcessInfo.processInfo.systemUptime
        let connection = try Self.openStore(at: databaseURL, usesPrefixIndex: usesPrefixIndex)
        db = connection
        hasPrefixIndex = usesPrefixIndex && Self.prefixIndexExists(on: connection)
        Self.logger.info("Text cache reconnected with \(Self.countRows(in: connection)) entries")
        Task(priority: .utility) { [weak self] in
            await self?.finishOpening()
        }
    }

    // MARK: - SQLite Helpers

    /// Runs the shared directory-create/open/schema/repair sequence used
    /// by init and lazy reconnect so both recover from the same triggers
    /// (including a file blocking the cache directory). On any failure the
    /// provisional handle is closed so no connection leaks and the caller
    /// is left with db == nil.
    private static func openStore(at databaseURL: URL, usesPrefixIndex: Bool) throws -> OpaquePointer {
        let appDir = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: appDir,
            withIntermediateDirectories: true,
            attributes: PrivateStorageProtection.ownerOnlyDirectoryAttributes
        )
        PrivateStorageProtection.apply(to: appDir)
        let connection = try openDatabase(at: databaseURL)
        do {
            guard sqlite3_create_function_v2(
                connection, "unicode_contains", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC,
                nil, textCacheUnicodeContains, nil, nil, nil
            ) == SQLITE_OK else {
                throw sqliteError(message: "Failed to register Unicode text search", on: connection)
            }
            try createSchema(on: connection)
            // A partial index, such as triggers without their state table,
            // would fail every frame_text write; remove it before anything runs.
            let prefixObjects = prefixSchemaObjectCount(on: connection)
            // A state table from before fingerprints cannot be validated.
            let stateLacksFingerprint = prefixObjects > 0 && !((try? hasRows(
                "SELECT 1 FROM pragma_table_info('frame_text_prefix_state') WHERE name = 'fingerprint';",
                on: connection
            )) ?? false)
            if prefixObjects > 0, prefixObjects < prefixSchemaNames.count || stateLacksFingerprint {
                logger.error("Removing incomplete prefix search index (\(prefixObjects) of \(prefixSchemaNames.count) objects)")
                dropPrefixSchema(on: connection)
            }
            if usesPrefixIndex {
                createPrefixIndexIfPossible(on: connection)
            }
            try repairIndexIfNeeded(on: connection)
        } catch {
            sqlite3_close(connection)
            throw error
        }
        return connection
    }

    private static func openDatabase(at databaseURL: URL) throws -> OpaquePointer {
        try FrameStoreFile.requireNotSymbolicLink(
            at: databaseURL,
            description: "text cache database"
        )
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &connection, flags, nil) == SQLITE_OK,
              let connection else {
            // sqlite3_open_v2 may still hand back a handle on failure:
            // capture the error message before closing so it cannot leak.
            let error = sqliteError(message: "Failed to open text cache database", on: connection)
            if let connection {
                sqlite3_close(connection)
            }
            throw error
        }

        // A closing connection checkpoints the WAL under an exclusive lock;
        // without a busy timeout, opening a new connection during that window
        // fails instantly and permanently disables the cache for the session.
        sqlite3_busy_timeout(connection, busyTimeoutMilliseconds)

        do {
            try execute("PRAGMA journal_mode=WAL;", on: connection)
            try execute("PRAGMA synchronous=NORMAL;", on: connection)
            try execute("PRAGMA temp_store=MEMORY;", on: connection)
        } catch {
            // The provisional handle is not visible to callers yet; close it
            // here so a pragma failure cannot leak the connection.
            sqlite3_close(connection)
            throw error
        }

        return connection
    }

    private static func createSchema(on db: OpaquePointer) throws {
        try execute(
            """
            CREATE TABLE IF NOT EXISTS frame_text (
                frame_id TEXT PRIMARY KEY,
                timestamp REAL NOT NULL,
                text TEXT NOT NULL
            );
            """
            ,
            on: db
        )
        try execute(
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS frame_text_fts USING fts5(
                frame_id UNINDEXED,
                text,
                tokenize = 'unicode61 remove_diacritics 2'
            );
            """
            ,
            on: db
        )
        try execute(
            """
            CREATE TABLE IF NOT EXISTS frame_search_layout (
                frame_id TEXT PRIMARY KEY,
                updated_at REAL NOT NULL,
                layout_json TEXT NOT NULL
            );
            """
            ,
            on: db
        )
        try execute("CREATE INDEX IF NOT EXISTS idx_frame_text_timestamp ON frame_text(timestamp DESC);", on: db)
        // One row while a clear still owes the disk its cleanup; see
        // `finishPendingCleanup`. `step` is 'vacuum' or 'truncate'.
        try execute(
            """
            CREATE TABLE IF NOT EXISTS pending_cleanup (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                step TEXT NOT NULL
            );
            """
            ,
            on: db
        )
    }

    /// FTS5 maintains its own durable inverted index; routine rebuilds are
    /// unnecessary and quadratic with history size. Rebuild only when the FTS
    /// table drifts from the primary table, including same-count missing or
    /// duplicate rows.
    private static func repairIndexIfNeeded(on db: OpaquePointer) throws {
        let primaryCount = (try? withPreparedStatement("SELECT COUNT(*) FROM frame_text;", on: db) { statement in
            sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
        }) ?? 0

        let ftsCount = (try? withPreparedStatement("SELECT COUNT(*) FROM frame_text_fts;", on: db) { statement in
            sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
        }) ?? 0

        let missingFromFTS = (try? hasRows(
            "SELECT frame_id FROM frame_text EXCEPT SELECT frame_id FROM frame_text_fts LIMIT 1;",
            on: db
        )) ?? true
        let staleInFTS = (try? hasRows(
            "SELECT frame_id FROM frame_text_fts EXCEPT SELECT frame_id FROM frame_text LIMIT 1;",
            on: db
        )) ?? true
        let staleTextInFTS = (try? hasRows(
            """
            SELECT frame_text.frame_id
            FROM frame_text
            JOIN frame_text_fts ON frame_text.frame_id = frame_text_fts.frame_id
            WHERE frame_text.text <> frame_text_fts.text
            LIMIT 1;
            """,
            on: db
        )) ?? true

        guard primaryCount != ftsCount || missingFromFTS || staleInFTS || staleTextInFTS else { return }

        Self.logger.info("Repairing FTS index (primary=\(primaryCount), fts=\(ftsCount))")
        try execute("BEGIN IMMEDIATE;", on: db)
        do {
            try execute("DELETE FROM frame_text_fts;", on: db)
            try execute("INSERT INTO frame_text_fts(frame_id, text) SELECT frame_id, text FROM frame_text;", on: db)
            if prefixIndexExists(on: db) {
                // Repair renumbers frame_text_fts rows, so the prefix copy is
                // void; voiding in the same transaction survives a kill.
                try execute("UPDATE frame_text_prefix_state SET built_through = -1, complete = 0;", on: db)
            }
            try execute("COMMIT;", on: db)
        } catch {
            try? execute("ROLLBACK;", on: db)
            throw error
        }
    }

    private static func hasRows(_ sql: String, on db: OpaquePointer) throws -> Bool {
        try withPreparedStatement(sql, on: db) { statement in
            sqlite3_step(statement) == SQLITE_ROW
        }
    }

    private static func countRows(in db: OpaquePointer) -> Int {
        (try? withPreparedStatement("SELECT COUNT(*) FROM frame_text;", on: db) { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else {
                return 0
            }

            return Int(sqlite3_column_int64(statement, 0))
        }) ?? 0
    }

    private func migrateLegacyCacheIfNeeded() {
        do {
            try migrateLegacyJSONIfNeeded()
        } catch {
            Self.logger.error("Failed to migrate legacy OCR cache: \(error.localizedDescription)")
        }
    }

    private func migrateLegacyJSONIfNeeded() throws {
        guard count == 0,
              FileManager.default.fileExists(atPath: legacyCacheURL.path),
              let data = try? Data(contentsOf: legacyCacheURL),
              let legacy = try? JSONDecoder().decode([UUID: String].self, from: data),
              !legacy.isEmpty else {
            return
        }

        let migrationTimestamp = Date.distantPast.timeIntervalSince1970
        try withDataTransaction {
            try withPreparedStatement(
                """
                INSERT INTO frame_text (frame_id, timestamp, text)
                VALUES (?, ?, ?)
                ON CONFLICT(frame_id) DO UPDATE SET
                    timestamp = excluded.timestamp,
                    text = excluded.text;
                """
            ) { upsert in
                try withPreparedStatement("INSERT INTO frame_text_fts(frame_id, text) VALUES (?, ?);") { insertFTS in
                    for (id, text) in legacy {
                        reset(upsert)
                        guard bindFrameID(id, to: upsert, index: 1),
                              bindDouble(migrationTimestamp, to: upsert, index: 2),
                              bindText(text, to: upsert, index: 3),
                              sqlite3_step(upsert) == SQLITE_DONE else {
                            throw sqliteError(message: "Failed to migrate legacy cache row")
                        }

                        reset(insertFTS)
                        guard bindFrameID(id, to: insertFTS, index: 1),
                              bindText(text, to: insertFTS, index: 2),
                              sqlite3_step(insertFTS) == SQLITE_DONE else {
                            throw sqliteError(message: "Failed to migrate legacy FTS row")
                        }
                    }
                }
            }
        }
        // Rebuilt by the caller's next loadFTSFrameIDs() or by search misses.
        // Drop the version too: a search may already have loaded an empty
        // map, and this connection's writes do not bump PRAGMA data_version.
        frameIDsByFTSRowID = [:]
        ftsRowIDsByFrameID = [:]
        ftsMapDataVersion = nil

        Self.logger.info("Migrated \(legacy.count) legacy OCR cache entries into SQLite")
    }

    private func delete(frameIDs: [UUID]) throws {
        guard !frameIDs.isEmpty else { return }

        for chunk in chunked(frameIDs, size: Self.inClauseChunkSize) {
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            try withDataTransaction {
                let prefixState = try readPrefixIndexState()
                let prefixRowIDs = prefixState == nil ? [] : try ftsRowIDs(for: chunk)
                let deletePrimarySQL = "DELETE FROM frame_text WHERE frame_id IN (\(placeholders));"
                let deleteFTSSQL = "DELETE FROM frame_text_fts WHERE frame_id IN (\(placeholders));"
                let deleteLayoutSQL = "DELETE FROM frame_search_layout WHERE frame_id IN (\(placeholders));"
                try withPreparedStatement(deletePrimarySQL) { deletePrimary in
                    guard bindFrameIDs(chunk, to: deletePrimary) else {
                        throw sqliteError(message: "Failed binding primary delete frame ID")
                    }
                    guard sqlite3_step(deletePrimary) == SQLITE_DONE else {
                        throw sqliteError(message: "Failed deleting primary rows")
                    }
                }
                try withPreparedStatement(deleteFTSSQL) { deleteFTS in
                    guard bindFrameIDs(chunk, to: deleteFTS) else {
                        throw sqliteError(message: "Failed binding FTS delete frame ID")
                    }
                    guard sqlite3_step(deleteFTS) == SQLITE_DONE else {
                        throw sqliteError(message: "Failed deleting FTS rows")
                    }
                }
                try withPreparedStatement(deleteLayoutSQL) { deleteLayout in
                    guard bindFrameIDs(chunk, to: deleteLayout) else {
                        throw sqliteError(message: "Failed binding search layout delete frame ID")
                    }
                    guard sqlite3_step(deleteLayout) == SQLITE_DONE else {
                        throw sqliteError(message: "Failed deleting search layout rows")
                    }
                }
                if var prefixState {
                    let removed = prefixRowIDs.filter { prefixState.covers($0.rowID) }
                    try deletePrefixIndexRows(removed.map(\.rowID))
                    for row in removed {
                        prefixState.fingerprint &-= Self.prefixRowDigest(row.rowID, frameKey: row.frameKey.utf8)
                    }
                    try writePrefixIndexState(prefixState)
                }
            }
            forgetFTSRows(for: chunk)
        }
    }

    // MARK: - Prefix index

    private struct PrefixIndexState {
        var builtThrough: Int64
        var complete: Bool
        /// Wrapping sum of `prefixRowDigest` over the rows in the index, so
        /// a launch can tell whether they still map to the same frames.
        var fingerprint: Int64

        /// Whether a row with this `frame_text_fts` rowid belongs in the
        /// index now; later rows are left to the background copy.
        func covers(_ rowID: Int64) -> Bool {
            builtThrough >= 0 && rowID <= builtThrough
        }
    }

    /// Creates the index, its state row and the `frame_text` triggers in one
    /// transaction, or nothing when this SQLite lacks contentless deletes.
    /// The triggers mark the copy void whenever text changes without this
    /// code re-asserting the state in the same transaction (an older app
    /// version, another connection), and empty the index when every frame
    /// is deleted so an older version's Clear also removes its words.
    private static func createPrefixIndexIfPossible(on db: OpaquePointer) {
        guard !prefixIndexExists(on: db) else { return }
        do {
            try execute("BEGIN IMMEDIATE;", on: db)
            do {
                try execute(
                    """
                    CREATE VIRTUAL TABLE frame_text_prefix_fts USING fts5(
                        text,
                        content = '',
                        contentless_delete = 1,
                        tokenize = 'unicode61 remove_diacritics 2',
                        prefix = '1 2'
                    );
                    CREATE TABLE frame_text_prefix_state (
                        id INTEGER PRIMARY KEY CHECK (id = 1),
                        built_through INTEGER NOT NULL,
                        complete INTEGER NOT NULL,
                        fingerprint INTEGER NOT NULL DEFAULT 0
                    );
                    -- An empty store's empty index is already complete.
                    INSERT INTO frame_text_prefix_state(id, built_through, complete)
                    SELECT 1, -1, 0 WHERE EXISTS (SELECT 1 FROM frame_text)
                    UNION ALL
                    SELECT 1, \(prefixIndexCopied), 1 WHERE NOT EXISTS (SELECT 1 FROM frame_text);
                    CREATE TRIGGER frame_text_prefix_stale_on_insert AFTER INSERT ON frame_text BEGIN
                        UPDATE frame_text_prefix_state SET built_through = -1, complete = 0;
                    END;
                    CREATE TRIGGER frame_text_prefix_stale_on_update AFTER UPDATE OF text ON frame_text BEGIN
                        UPDATE frame_text_prefix_state SET built_through = -1, complete = 0;
                    END;
                    CREATE TRIGGER frame_text_prefix_stale_on_delete AFTER DELETE ON frame_text BEGIN
                        UPDATE frame_text_prefix_state SET built_through = -1, complete = 0;
                    END;
                    CREATE TRIGGER frame_text_prefix_empty_on_clear AFTER DELETE ON frame_text
                    WHEN NOT EXISTS (SELECT 1 FROM frame_text) BEGIN
                        INSERT INTO frame_text_prefix_fts(frame_text_prefix_fts) VALUES('delete-all');
                    END;
                    """,
                    on: db
                )
                try execute("COMMIT;", on: db)
            } catch {
                try? execute("ROLLBACK;", on: db)
                throw error
            }
        } catch {
            logger.error("Prefix search index unavailable: \(error.localizedDescription)")
        }
    }

    private static let prefixTriggerNames = [
        "frame_text_prefix_stale_on_insert", "frame_text_prefix_stale_on_update",
        "frame_text_prefix_stale_on_delete", "frame_text_prefix_empty_on_clear"
    ]
    /// Every schema object a working index has, including FTS5's own tables.
    private static let prefixSchemaNames = prefixTriggerNames + [
        "frame_text_prefix_state", "frame_text_prefix_fts", "frame_text_prefix_fts_data",
        "frame_text_prefix_fts_idx", "frame_text_prefix_fts_config", "frame_text_prefix_fts_docsize"
    ]

    private static func prefixSchemaObjectCount(on db: OpaquePointer) -> Int {
        let names = prefixSchemaNames.map { "'\($0)'" }.joined(separator: ",")
        return (try? withPreparedStatement(
            "SELECT COUNT(*) FROM sqlite_schema WHERE name IN (\(names));", on: db
        ) { statement in
            sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
        }) ?? 0
    }

    private static func prefixSchemaPresent(on db: OpaquePointer) -> Bool {
        prefixSchemaObjectCount(on: db) > 0
    }

    /// Drops the index, its state and its triggers in one transaction. When
    /// a damaged FTS table cannot be dropped, the state and triggers, which
    /// are what `frame_text` writes run, are dropped in their own transaction
    /// first. Returns whether nothing that `frame_text` writes run is left.
    @discardableResult
    private static func dropPrefixSchema(on db: OpaquePointer) -> Bool {
        let dropTriggersAndState = prefixTriggerNames.map { "DROP TRIGGER IF EXISTS \($0);" }.joined()
            + "DROP TABLE IF EXISTS frame_text_prefix_state;"
        do {
            try executeInTransaction(dropTriggersAndState + "DROP TABLE IF EXISTS frame_text_prefix_fts;", on: db)
            return true
        } catch {
            logger.error("Failed to remove prefix search index: \(error.localizedDescription)")
        }
        do {
            try executeInTransaction(dropTriggersAndState, on: db)
        } catch {
            logger.error("Failed to remove prefix search triggers: \(error.localizedDescription)")
            return false
        }
        do {
            try executeInTransaction("DROP TABLE IF EXISTS frame_text_prefix_fts;", on: db)
        } catch {
            logger.error("Failed to remove damaged prefix search table: \(error.localizedDescription)")
        }
        return true
    }

    private static func executeInTransaction(_ sql: String, on db: OpaquePointer) throws {
        try execute("BEGIN IMMEDIATE;", on: db)
        do {
            try execute(sql, on: db)
            try execute("COMMIT;", on: db)
        } catch {
            try? execute("ROLLBACK;", on: db)
            throw error
        }
    }

    /// Removes an index that failed, so it never blocks OCR writes, prune
    /// or Clear. Searches fall back at once; the index is rebuilt at the next
    /// launch, or when the setting is turned on again.
    private func removeBrokenPrefixIndex() {
        hasPrefixIndex = false
        prefixIndexUnavailable = true
        prefixIndexValidated = false
        guard let db else { return }
        Self.dropPrefixSchema(on: db)
    }

    /// Runs a write of OCR data. If it fails while this connection uses the
    /// index or any index object exists, the index is removed in its own
    /// transaction and the write is retried once without it, so the real
    /// data never depends on the index. That covers an index another
    /// connection removed while this one still expects it.
    private func withDataTransaction(_ body: () throws -> Void) throws {
        do {
            try withTransaction(body)
        } catch {
            guard let db, hasPrefixIndex || Self.prefixSchemaPresent(on: db) else { throw error }
            Self.logger.error("Write failed with the prefix search index present; removing it: \(error.localizedDescription)")
            removeBrokenPrefixIndex()
            try withTransaction(body)
        }
    }

    private static func prefixIndexExists(on db: OpaquePointer) -> Bool {
        (try? hasRows(
            "SELECT 1 FROM sqlite_schema WHERE name = 'frame_text_prefix_state';",
            on: db
        )) ?? false
    }

    /// Turns the Faster search setting on or off for this launch and later
    /// ones. On builds the index in the background while the existing search
    /// serves; off falls back at once, then drops the index and its triggers
    /// in one transaction and compacts the file to reclaim their space.
    func setPrefixIndexEnabled(_ enabled: Bool) {
        guard enabled != usesPrefixIndex else { return }
        usesPrefixIndex = enabled
        guard let db else { return }
        if enabled {
            Self.createPrefixIndexIfPossible(on: db)
            hasPrefixIndex = Self.prefixIndexExists(on: db)
            prefixIndexUnavailable = false
            startPrefixIndexBuildIfNeeded()
        } else {
            // A running build sees no index at its next batch and stops.
            hasPrefixIndex = false
            prefixIndexValidated = false
            dropPrefixIndex()
        }
    }

    /// Drops the index and its triggers, then compacts like `clear()`. Does
    /// nothing, including no compaction, when the store has no index.
    private func dropPrefixIndex() {
        guard let db, Self.prefixSchemaPresent(on: db) else { return }
        guard Self.dropPrefixSchema(on: db) else { return }
        Self.logger.info("Removed prefix search index")
        do {
            try execute("VACUUM;")
            try checkpointTruncate()
        } catch {
            Self.logger.error("Compacting after removing prefix search index failed: \(error.localizedDescription)")
        }
    }

    private func readPrefixIndexState() throws -> PrefixIndexState? {
        guard hasPrefixIndex else { return nil }
        return try withPreparedStatement(
            "SELECT built_through, complete, fingerprint FROM frame_text_prefix_state WHERE id = 1;"
        ) { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else {
                throw sqliteError(message: "Failed to read prefix index state")
            }
            return PrefixIndexState(
                builtThrough: sqlite3_column_int64(statement, 0),
                complete: sqlite3_column_int(statement, 1) == 1,
                fingerprint: sqlite3_column_int64(statement, 2)
            )
        }
    }

    private func writePrefixIndexState(_ state: PrefixIndexState) throws {
        try withPreparedStatement(
            "UPDATE frame_text_prefix_state SET built_through = ?, complete = ?, fingerprint = ? WHERE id = 1;"
        ) { statement in
            guard sqlite3_bind_int64(statement, 1, state.builtThrough) == SQLITE_OK,
                  sqlite3_bind_int(statement, 2, state.complete ? 1 : 0) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 3, state.fingerprint) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else {
                throw sqliteError(message: "Failed to write prefix index state")
            }
        }
    }

    /// Contentless FTS5 indexes a repeated rowid twice, so every insert first
    /// deletes the rowid.
    private func insertPrefixIndexRow(_ rowID: Int64, text: String) throws {
        try deletePrefixIndexRows([rowID])
        try withPreparedStatement("INSERT INTO frame_text_prefix_fts(rowid, text) VALUES (?, ?);") { insert in
            guard sqlite3_bind_int64(insert, 1, rowID) == SQLITE_OK,
                  bindText(text, to: insert, index: 2),
                  sqlite3_step(insert) == SQLITE_DONE else {
                throw sqliteError(message: "Failed to insert prefix index row")
            }
        }
    }

    private func deletePrefixIndexRows(_ rowIDs: [Int64]) throws {
        guard !rowIDs.isEmpty else { return }
        try withPreparedStatement("DELETE FROM frame_text_prefix_fts WHERE rowid = ?;") { delete in
            for rowID in rowIDs {
                reset(delete)
                guard sqlite3_bind_int64(delete, 1, rowID) == SQLITE_OK,
                      sqlite3_step(delete) == SQLITE_DONE else {
                    throw sqliteError(message: "Failed to delete prefix index row")
                }
            }
        }
    }

    /// Current `frame_text_fts` rowids of these frames. Map entries are
    /// confirmed with a rowid lookup; frames the map cannot confirm fall back
    /// to a scan of the unindexed `frame_id` column.
    private func ftsRowIDs(for frameIDs: [UUID]) throws -> [(rowID: Int64, frameKey: String)] {
        var rowIDs: [(rowID: Int64, frameKey: String)] = []
        var unresolved: [UUID] = []
        try withPreparedStatement("SELECT 1 FROM frame_text_fts WHERE rowid = ? AND frame_id = ?;") { confirm in
            for frameID in frameIDs {
                guard let rowID = ftsRowIDsByFrameID[frameID] else {
                    unresolved.append(frameID)
                    continue
                }
                reset(confirm)
                guard sqlite3_bind_int64(confirm, 1, rowID) == SQLITE_OK,
                      bindFrameID(frameID, to: confirm, index: 2) else {
                    throw sqliteError(message: "Failed to confirm FTS rowid")
                }
                if sqlite3_step(confirm) == SQLITE_ROW {
                    rowIDs.append((rowID, frameID.uuidString))
                } else {
                    unresolved.append(frameID)
                }
            }
        }
        guard !unresolved.isEmpty else { return rowIDs }
        let placeholders = Array(repeating: "?", count: unresolved.count).joined(separator: ",")
        try withPreparedStatement("SELECT rowid, frame_id FROM frame_text_fts WHERE frame_id IN (\(placeholders));") { statement in
            guard bindFrameIDs(unresolved, to: statement) else {
                throw sqliteError(message: "Failed to bind FTS rowid lookup")
            }
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    rowIDs.append((sqlite3_column_int64(statement, 0), String(cString: sqlite3_column_text(statement, 1))))
                case SQLITE_DONE:
                    return
                default:
                    throw sqliteError(message: "Failed to look up FTS rowids")
                }
            }
        }
        return rowIDs
    }

    private func finishOpening() async {
        // A clear that an earlier launch could not finish cleaning up.
        finishPendingCleanup()
        migrateLegacyCacheIfNeeded()
        // A search may already have loaded it; rows written since resolve
        // through the map or, once, through SQLite.
        if ftsMapDataVersion == nil {
            loadFTSFrameIDs()
        }
        if usesPrefixIndex {
            startPrefixIndexBuildIfNeeded()
        } else {
            dropPrefixIndex()
        }
    }

    private func startPrefixIndexBuildIfNeeded() {
        guard hasPrefixIndex, prefixIndexBuild == nil, !prefixIndexUnavailable else { return }
        prefixIndexBuild = Task(priority: .utility) { [weak self] in
            await self?.buildPrefixIndex()
        }
    }

    /// Copies `frame_text_fts` into the prefix index in short transactions,
    /// yielding the actor between them so searches and OCR writes interleave.
    /// Progress is committed with each batch, so a killed build resumes.
    private func buildPrefixIndex() async {
        defer { prefixIndexBuild = nil }
        let startedAt = ProcessInfo.processInfo.systemUptime
        var copiedRows = 0
        var verificationFailed = false
        do {
            if let state = try readPrefixIndexState(), state.complete {
                // A persisted index is used only after it still has one row
                // per frame and its rows map to the same frames, which an
                // older version's FTS repair can change without a trigger.
                let checkStart = ProcessInfo.processInfo.systemUptime
                let matches = try prefixIndexCountMatches() && state.fingerprint == ftsFingerprint()
                let checkMilliseconds = (ProcessInfo.processInfo.systemUptime - checkStart) * 1_000
                #if DEBUG
                lastPrefixIndexLaunchCheckMilliseconds = checkMilliseconds
                #endif
                if matches {
                    prefixIndexValidated = true
                    Self.logger.info("Prefix search index checked (ms=\(Int(checkMilliseconds)))")
                    return
                }
                Self.logger.info("Prefix search index no longer matches; rebuilding")
                try withTransaction {
                    try writePrefixIndexState(PrefixIndexState(builtThrough: -1, complete: false, fingerprint: 0))
                }
            }
            while true {
                var finished = false
                try withTransaction {
                    guard var state = try readPrefixIndexState(), !state.complete else {
                        finished = true
                        return
                    }
                    if state.builtThrough < 0 {
                        try execute("INSERT INTO frame_text_prefix_fts(frame_text_prefix_fts) VALUES('delete-all');")
                        state.builtThrough = 0
                        state.fingerprint = 0
                    }
                    if state.builtThrough == Self.prefixIndexCopied {
                        state.complete = try prefixIndexMatchesFTS() && state.fingerprint == ftsFingerprint()
                        prefixIndexValidated = state.complete
                        if !state.complete {
                            state.builtThrough = -1
                            prefixIndexUnavailable = true
                            verificationFailed = true
                        }
                        finished = true
                    } else {
                        let batch = try copyPrefixIndexBatch(after: state.builtThrough)
                        copiedRows += batch.count
                        state.fingerprint &+= batch.fingerprint
                        state.builtThrough = batch.lastRowID ?? Self.prefixIndexCopied
                    }
                    try writePrefixIndexState(state)
                }
                if finished { break }
                #if DEBUG
                if let limit = prefixIndexBatchLimit {
                    prefixIndexBatchLimit = limit - 1
                    if limit <= 1 { return }
                }
                #endif
                await Task.yield()
            }
        } catch {
            Self.logger.error("Prefix search index build failed: \(error.localizedDescription)")
            removeBrokenPrefixIndex()
            return
        }
        // A build that stopped because the setting was turned off is quiet.
        guard verificationFailed || (copiedRows > 0 && (try? readPrefixIndexState())??.complete == true) else { return }
        let milliseconds = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
        if verificationFailed {
            Self.logger.error("Prefix search index failed verification (rows=\(copiedRows), ms=\(milliseconds))")
        } else {
            Self.logger.info("Prefix search index ready (rows=\(copiedRows), ms=\(milliseconds))")
        }
    }

    private func copyPrefixIndexBatch(after rowID: Int64) throws -> (count: Int, lastRowID: Int64?, fingerprint: Int64) {
        try withPreparedStatement(
            "SELECT rowid, text, frame_id FROM frame_text_fts WHERE rowid > ? ORDER BY rowid LIMIT ?;"
        ) { select in
            guard sqlite3_bind_int64(select, 1, rowID) == SQLITE_OK,
                  sqlite3_bind_int(select, 2, Self.prefixIndexBatchSize) == SQLITE_OK else {
                throw sqliteError(message: "Failed to bind prefix index copy")
            }
            return try withPreparedStatement(
                "INSERT INTO frame_text_prefix_fts(rowid, text) VALUES (?, ?);"
            ) { insert in
                var count = 0
                var lastRowID: Int64?
                var fingerprint: Int64 = 0
                while true {
                    switch sqlite3_step(select) {
                    case SQLITE_ROW:
                        let copiedRowID = sqlite3_column_int64(select, 0)
                        reset(insert)
                        guard sqlite3_bind_int64(insert, 1, copiedRowID) == SQLITE_OK,
                              sqlite3_bind_value(insert, 2, sqlite3_column_value(select, 1)) == SQLITE_OK,
                              sqlite3_step(insert) == SQLITE_DONE else {
                            throw sqliteError(message: "Failed to copy prefix index row")
                        }
                        fingerprint &+= Self.prefixRowDigest(copiedRowID, frameKey: Self.columnBytes(select, 2))
                        count += 1
                        lastRowID = copiedRowID
                    case SQLITE_DONE:
                        return (count, lastRowID, fingerprint)
                    default:
                        throw sqliteError(message: "Failed to read rows for prefix index")
                    }
                }
            }
        }
    }

    /// Verification before searches switch over: the same rowids as
    /// `frame_text_fts`, and the same hits for common one-letter prefixes.
    private func prefixIndexMatchesFTS() throws -> Bool {
        let rowIDDifference = try withPreparedStatement(
            """
            SELECT
                (SELECT COUNT(*) FROM (SELECT rowid FROM frame_text_fts EXCEPT SELECT rowid FROM frame_text_prefix_fts))
                + (SELECT COUNT(*) FROM (SELECT rowid FROM frame_text_prefix_fts EXCEPT SELECT rowid FROM frame_text_fts));
            """
        ) { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else {
                throw sqliteError(message: "Failed to compare prefix index rowids")
            }
            return sqlite3_column_int64(statement, 0)
        }
        guard rowIDDifference == 0 else { return false }
        for probe in ["\"a\"*", "\"e\"*", "\"s\"*", "\"t\"*"] {
            let counts = try ["frame_text_fts", "frame_text_prefix_fts"].map { table in
                try withPreparedStatement("SELECT COUNT(*) FROM \(table) WHERE \(table) MATCH ?;") { statement in
                    guard bindText(probe, to: statement, index: 1),
                          sqlite3_step(statement) == SQLITE_ROW else {
                        throw sqliteError(message: "Failed to probe prefix index")
                    }
                    return sqlite3_column_int64(statement, 0)
                }
            }
            guard counts[0] == counts[1] else { return false }
        }
        return true
    }

    /// Order-independent digest of one rowid→frame pair, stable across
    /// launches: FNV-1a of the stored frame ID mixed with the rowid.
    private static func prefixRowDigest<Bytes: Sequence>(_ rowID: Int64, frameKey: Bytes) -> Int64
    where Bytes.Element == UInt8 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in frameKey {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        var mixed = hash ^ (UInt64(bitPattern: rowID) &* 0x9e37_79b9_7f4a_7c15)
        mixed = (mixed ^ (mixed >> 30)) &* 0xbf58_476d_1ce4_e5b9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94d0_49bb_1331_11eb
        return Int64(bitPattern: mixed ^ (mixed >> 31))
    }

    private static func columnBytes(_ statement: OpaquePointer, _ column: Int32) -> UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: sqlite3_column_text(statement, column), count: Int(sqlite3_column_bytes(statement, column)))
    }

    /// Digest of every current `frame_text_fts` rowid→frame pair.
    private func ftsFingerprint() throws -> Int64 {
        try withPreparedStatement("SELECT rowid, frame_id FROM frame_text_fts;") { statement in
            var fingerprint: Int64 = 0
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    fingerprint &+= Self.prefixRowDigest(sqlite3_column_int64(statement, 0), frameKey: Self.columnBytes(statement, 1))
                case SQLITE_DONE:
                    return fingerprint
                default:
                    throw sqliteError(message: "Failed to fingerprint FTS rows")
                }
            }
        }
    }

    /// Cheap launch check that a verified index still has one row per frame.
    private func prefixIndexCountMatches() throws -> Bool {
        let counts = try ["frame_text", "frame_text_prefix_fts"].map { table in
            try withPreparedStatement("SELECT COUNT(*) FROM \(table);") { statement in
                guard sqlite3_step(statement) == SQLITE_ROW else {
                    throw sqliteError(message: "Failed to count prefix index rows")
                }
                return sqlite3_column_int64(statement, 0)
            }
        }
        return counts[0] == counts[1]
    }

    // MARK: - FTS rowid map

    private func dataVersion() throws -> Int64 {
        try withPreparedStatement("PRAGMA data_version;") { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else {
                throw sqliteError(message: "Failed to read data version")
            }
            return sqlite3_column_int64(statement, 0)
        }
    }

    private func loadFTSFrameIDs() {
        frameIDsByFTSRowID = [:]
        ftsRowIDsByFrameID = [:]
        ftsMapDataVersion = nil
        do {
            ftsMapDataVersion = try dataVersion()
            try withPreparedStatement("SELECT rowid, frame_id FROM frame_text_fts;") { statement in
                while true {
                    switch sqlite3_step(statement) {
                    case SQLITE_ROW:
                        if let cText = sqlite3_column_text(statement, 1),
                           let frameID = UUID(uuidString: String(cString: cText)) {
                            recordFTSRow(sqlite3_column_int64(statement, 0), for: frameID)
                        }
                    case SQLITE_DONE:
                        return
                    default:
                        throw sqliteError(message: "Failed to load FTS frame IDs")
                    }
                }
            }
        } catch {
            // Leave the map unloaded so the open or the next search retries.
            ftsMapDataVersion = nil
            Self.logger.error("Failed to load FTS frame IDs: \(error.localizedDescription)")
        }
    }

    private func recordFTSRow(_ rowID: Int64, for frameID: UUID) {
        if let previousRowID = ftsRowIDsByFrameID.updateValue(rowID, forKey: frameID),
           previousRowID != rowID,
           frameIDsByFTSRowID[previousRowID] == frameID {
            frameIDsByFTSRowID[previousRowID] = nil
        }
        // SQLite may reuse the rowid of a deleted row for a new one.
        if let displacedFrameID = frameIDsByFTSRowID.updateValue(frameID, forKey: rowID),
           displacedFrameID != frameID,
           ftsRowIDsByFrameID[displacedFrameID] == rowID {
            ftsRowIDsByFrameID[displacedFrameID] = nil
        }
    }

    private func forgetFTSRows(for frameIDs: [UUID]) {
        for frameID in frameIDs {
            if let rowID = ftsRowIDsByFrameID.removeValue(forKey: frameID),
               frameIDsByFTSRowID[rowID] == frameID {
                frameIDsByFTSRowID[rowID] = nil
            }
        }
    }

    private func allCachedFrameIDs() throws -> [UUID] {
        try withPreparedStatement("SELECT frame_id FROM frame_text;") { statement in
            var ids: [UUID] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let cText = sqlite3_column_text(statement, 0) else { continue }
                let raw = String(cString: cText)
                if let id = UUID(uuidString: raw) {
                    ids.append(id)
                }
            }
            return ids
        }
    }

    private func withTransaction(_ body: () throws -> Void) throws {
        mutationTransactionCount += 1
        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            try body()
            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    private static func execute(_ sql: String, on db: OpaquePointer) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw sqliteError(message: "SQL execution failed: \(sql)", on: db)
        }
    }

    private func execute(_ sql: String) throws {
        guard let db else { throw sqliteError(message: "Database is not open") }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw sqliteError(message: "SQL execution failed: \(sql)")
        }
    }

    private static func withPreparedStatement<T>(
        _ sql: String,
        on db: OpaquePointer,
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        let statement = try prepare(sql, on: db)
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private func withPreparedStatement<T>(
        _ sql: String,
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        guard let db else { throw sqliteError(message: "Database is not open") }
        return try Self.withPreparedStatement(sql, on: db, body)
    }

    private static func prepare(_ sql: String, on db: OpaquePointer) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw sqliteError(message: "Failed to prepare SQL: \(sql)", on: db)
        }
        return statement
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw sqliteError(message: "Database is not open") }
        return try Self.prepare(sql, on: db)
    }

    private func reset(_ statement: OpaquePointer) {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
    }

    private func bindFrameID(_ frameID: UUID, to statement: OpaquePointer, index: Int32 = 1) -> Bool {
        bindText(frameID.uuidString, to: statement, index: index)
    }

    private func bindFrameIDs(_ frameIDs: [UUID], to statement: OpaquePointer, startingAt index: Int32 = 1) -> Bool {
        var bindIndex = index
        for frameID in frameIDs {
            guard bindFrameID(frameID, to: statement, index: bindIndex) else {
                return false
            }
            bindIndex += 1
        }
        return true
    }

    private func bindText(_ value: String, to statement: OpaquePointer, index: Int32) -> Bool {
        value.withCString { cString in
            sqlite3_bind_text(statement, index, cString, -1, Self.sqliteTransient) == SQLITE_OK
        }
    }

    private func bindDouble(_ value: Double, to statement: OpaquePointer, index: Int32) -> Bool {
        sqlite3_bind_double(statement, index, value) == SQLITE_OK
    }

    private func withQueryCancellation<T>(
        _ cancellation: TextCacheQueryCancellationState,
        _ body: () throws -> T
    ) throws -> T {
        guard let db else { throw sqliteError(message: "Database is not open") }
        sqlite3_progress_handler(
            db,
            1_000,
            textCacheProgressHandler,
            Unmanaged.passUnretained(cancellation).toOpaque()
        )
        defer { sqlite3_progress_handler(db, 0, nil, nil) }
        try Task.checkCancellation()
        return try body()
    }

    private func searchFrameIDs(
        query: String,
        matchQuery: String?,
        includesSubstringFallback: Bool,
        literalTokens: [String],
        asciiMatchQuery: String?,
        sinceEpoch: TimeInterval?
    ) throws -> Set<UUID> {
        // One read transaction, so the index state, the MATCH, the rowid
        // lookups and the filters all see the same snapshot.
        #if DEBUG
        if let hook = beforeSearchSnapshotHookForTesting {
            beforeSearchSnapshotHookForTesting = nil
            hook()
        }
        #endif
        try execute("BEGIN;")
        defer {
            if (try? execute("COMMIT;")) == nil { _ = try? execute("ROLLBACK;") }
        }
        // The map is reloaded before the search starts; if another connection
        // committed since, its rowids may belong to other frames, so this
        // snapshot resolves every hit from SQLite instead.
        let mapIsCurrent = ftsMapDataVersion != nil && (try? dataVersion()) == ftsMapDataVersion
        var matches = Set<UUID>()
        func collectMatches(from table: String, matchQuery: String) throws {
            try withPreparedStatement(
                "SELECT rowid FROM \(table) WHERE \(table) MATCH ?;"
            ) { statement in
                guard bindText(matchQuery, to: statement, index: 1) else {
                    throw sqliteError(message: "Text search query failed to bind")
                }
                try withPreparedStatement("SELECT frame_id FROM frame_text_fts WHERE rowid = ?;") { lookup in
                    while true {
                        let stepResult = sqlite3_step(statement)
                        guard stepResult == SQLITE_ROW else {
                            guard stepResult == SQLITE_DONE else {
                                throw sqliteError(message: "Text search query failed")
                            }
                            return
                        }
                        let rowID = sqlite3_column_int64(statement, 0)
                        if mapIsCurrent, let frameID = frameIDsByFTSRowID[rowID] {
                            matches.insert(frameID)
                            continue
                        }
                        #if DEBUG
                        ftsRowIDMissCount += 1
                        #endif
                        reset(lookup)
                        guard sqlite3_bind_int64(lookup, 1, rowID) == SQLITE_OK,
                              sqlite3_step(lookup) == SQLITE_ROW,
                              let cText = sqlite3_column_text(lookup, 0),
                              let frameID = UUID(uuidString: String(cString: cText)) else {
                            continue
                        }
                        recordFTSRow(rowID, for: frameID)
                        matches.insert(frameID)
                    }
                }
            }
        }
        if let matchQuery {
            // Read inside the snapshot with no suspension point before the
            // MATCH, so a build that voids and empties the index cannot run
            // in between. An index voided by an outside write is rebuilt at
            // the next launch; searches never write.
            // A commit from another connection after the launch-time check
            // (mapIsCurrent false) may have renumbered rows under the index.
            let usesPrefixIndex = mapIsCurrent && prefixIndexValidated
                && (try? readPrefixIndexState())??.complete == true
            #if DEBUG
            if usesPrefixIndex { prefixIndexSearchCount += 1 }
            #endif
            do {
                try collectMatches(from: usesPrefixIndex ? "frame_text_prefix_fts" : "frame_text_fts", matchQuery: matchQuery)
            } catch where usesPrefixIndex && !Task.isCancelled && db.map(sqlite3_errcode) != SQLITE_INTERRUPT {
                // A damaged index must not fail the search: answer from the
                // main table and stop using the index until it is rebuilt.
                Self.logger.error("Prefix search index query failed; searching without it: \(error.localizedDescription)")
                hasPrefixIndex = false
                prefixIndexUnavailable = true
                prefixIndexValidated = false
                matches.removeAll()
                try collectMatches(from: "frame_text_fts", matchQuery: matchQuery)
            }
        }
        if includesSubstringFallback {
            #if DEBUG
            substringSearchCount += 1
            #endif
            let literalPredicates: String
            if literalTokens.isEmpty {
                // Preserve the established punctuation-only literal search.
                literalPredicates = "instr(lower(text), lower(?)) > 0"
            } else {
                // Each Unicode token can independently use a substring or an
                // accent-folded FTS prefix; ASCII tokens remain FTS-only.
                literalPredicates = Array(
                    repeating: "(unicode_contains(text, ?) OR frame_id IN (SELECT frame_id FROM frame_text_fts WHERE frame_text_fts MATCH ?))",
                    count: literalTokens.count
                )
                    .joined(separator: " AND ")
            }
            let asciiPredicate = asciiMatchQuery == nil
                ? ""
                : " AND frame_id IN (SELECT frame_id FROM frame_text_fts WHERE frame_text_fts MATCH ?)"
            let sql = "SELECT frame_id FROM frame_text WHERE \(literalPredicates)\(asciiPredicate);"
            try withPreparedStatement(sql) { statement in
                var bindIndex: Int32 = 1
                if literalTokens.isEmpty {
                    guard bindText(query, to: statement, index: bindIndex) else {
                        throw sqliteError(message: "Text search query failed to bind")
                    }
                    bindIndex += 1
                } else {
                    for token in literalTokens {
                        guard let tokenMatchQuery = ftsQuery(from: token),
                              bindText(token, to: statement, index: bindIndex),
                              bindText(tokenMatchQuery, to: statement, index: bindIndex + 1) else {
                            throw sqliteError(message: "Text search query failed to bind")
                        }
                        bindIndex += 2
                    }
                }
                if let asciiMatchQuery {
                    guard bindText(asciiMatchQuery, to: statement, index: bindIndex) else {
                        throw sqliteError(message: "Text search query failed to bind")
                    }
                }
                matches.formUnion(try readFrameIDs(from: statement, errorMessage: "Text search query failed"))
            }
        }
        if let sinceEpoch, !matches.isEmpty {
            try withPreparedStatement("SELECT frame_id FROM frame_text WHERE timestamp >= ?;") { statement in
                guard bindDouble(sinceEpoch, to: statement, index: 1) else {
                    throw sqliteError(message: "Text search query failed to bind")
                }
                matches.formIntersection(try readFrameIDs(from: statement, errorMessage: "Text search query failed"))
            }
        }
        return matches
    }

    private func readFrameIDs(from statement: OpaquePointer, errorMessage: String) throws -> [UUID] {
        var ids: [UUID] = []
        while true {
            let stepResult = sqlite3_step(statement)
            if stepResult == SQLITE_ROW {
                guard let cText = sqlite3_column_text(statement, 0) else { continue }
                if let id = UUID(uuidString: String(cString: cText)) {
                    ids.append(id)
                }
                continue
            }
            guard stepResult == SQLITE_DONE else { throw sqliteError(message: errorMessage) }
            return ids
        }
    }

    private func ftsQuery(
        from query: String,
        including predicate: (String) -> Bool = { _ in true }
    ) -> String? {
        let tokens = SearchQueryTokeniser.tokens(from: query).filter(predicate)
        guard !tokens.isEmpty else { return nil }

        return tokens
            .map { token in
                let escaped = token.replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(escaped)\"*"
            }
            .joined(separator: " AND ")
    }

    private static func sqliteError(message: String, on db: OpaquePointer?) -> TextCacheError {
        guard let db else { return .sqlite(message) }
        let code = sqlite3_extended_errcode(db)
        if let cText = sqlite3_errmsg(db) {
            return .sqlite("\(message) (\(String(cString: cText)))", code: code)
        }
        return .sqlite(message, code: code)
    }

    private func sqliteError(message: String) -> TextCacheError {
        Self.sqliteError(message: message, on: db)
    }

    private func chunked(_ frameIDs: [UUID], size: Int) -> [[UUID]] {
        guard size > 0 else { return [frameIDs] }
        var chunks: [[UUID]] = []
        chunks.reserveCapacity((frameIDs.count / size) + 1)

        var start = 0
        while start < frameIDs.count {
            let end = min(start + size, frameIDs.count)
            chunks.append(Array(frameIDs[start..<end]))
            start = end
        }
        return chunks
    }
}
