import Foundation
import SQLite3

/// Finishes a Clear History cleanup that an earlier launch left pending, for
/// launches that keep no history and so never open the stores otherwise.
/// It opens a store only while that store still asks for cleanup, retries
/// while another reader holds the cleanup off, then lets the stores close.
nonisolated enum PendingHistoryCleanup {
    /// Returns once nothing is pending, or when the task is cancelled.
    static func run(
        in directory: URL,
        usesPrefixIndex: Bool,
        retryInterval: Duration = .seconds(30),
        lockWaitMilliseconds: Int32 = 250
    ) async {
        let framesURL = directory.appendingPathComponent("frames.sqlite")
        let textURL = directory.appendingPathComponent("text_cache.sqlite")
        let framesPending = isPending(FrameDatabase.pendingCleanupQuery, in: framesURL)
        let textPending = isPending(TextCache.pendingCleanupQuery, in: textURL)
        guard framesPending || textPending else { return }
        await DiagnosticsLog.shared.log("Storage", "Finishing a history clear an earlier launch left pending")

        // Opening a store finishes its cleanup, waiting its usual time for readers.
        var store: FrameStore?
        if framesPending {
            do {
                store = try FrameStore(directory: directory)
            } catch {
                await DiagnosticsLog.shared.log(
                    "Storage",
                    "Could not open history to finish a clear: \(DiagnosticsLogFormat.describe(error))"
                )
            }
        }
        let cache = textPending ? TextCache(directory: directory, usesPrefixIndex: usesPrefixIndex) : nil
        await cache?.finishPendingCleanup()

        while !Task.isCancelled {
            let stillPending = (store != nil && isPending(FrameDatabase.pendingCleanupQuery, in: framesURL))
                || (cache != nil && isPending(TextCache.pendingCleanupQuery, in: textURL))
            guard stillPending else {
                await DiagnosticsLog.shared.log("Storage", "Finished the pending history clear")
                return
            }
            try? await Task.sleep(for: retryInterval)
            await store?.retryPendingCleanup(lockWaitMilliseconds: lockWaitMilliseconds)
            await cache?.finishPendingCleanup(lockWaitMilliseconds: lockWaitMilliseconds)
        }
    }

    /// Never creates a database: a missing file or table reads as nothing pending.
    private static func isPending(_ query: String, in databaseURL: URL) -> Bool {
        var connection: OpaquePointer?
        var statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
            sqlite3_close(connection)
        }
        guard (try? FrameStoreFile.requireNotSymbolicLink(at: databaseURL, description: "history database")) != nil,
              sqlite3_open_v2(databaseURL.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_prepare_v2(connection, query, -1, &statement, nil) == SQLITE_OK else {
            return false
        }
        return sqlite3_step(statement) == SQLITE_ROW
    }
}
