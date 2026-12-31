import Foundation
import XCTest
@testable import JustNow

final class PendingHistoryCleanupTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendingHistoryCleanupTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    /// A Rewind launch clears history while the local MCP server is reading,
    /// then ends before its retry gets through. Watch on its own never opens
    /// the stores for capture, so it has to finish that cleanup itself.
    func testWatchOnlyLaunchFinishesAClearAnEarlierLaunchLeftPending() async throws {
        let marker = "zqxwatchonlymarker5150"
        let framesURL = directory.appendingPathComponent("frames.sqlite")
        let textURL = directory.appendingPathComponent("text_cache.sqlite")
        let store = try FrameStore(directory: directory)
        let start = Date()
        _ = try await store.beginCaptureSession(at: start)
        for hash in 1...3 {
            _ = try await store.recordTestCapture(
                try XCTUnwrap(TestImageFactory.makeImage(width: 8, height: 8) { x, y in
                    (UInt8(x * 30), UInt8(y * 30), UInt8(hash * 60))
                }),
                timestamp: start,
                hash: UInt64(hash),
                displayName: "\(marker) display"
            )
        }
        let cache = TextCache(directory: directory)
        for index in 0..<20 {
            await cache.setText("\(marker) row \(index)", for: UUID())
        }
        let frameReader = try HeldSQLiteReader(databaseURL: framesURL, sql: "SELECT display_name FROM frames;")
        let textReader = try HeldSQLiteReader(databaseURL: textURL, sql: "SELECT text FROM frame_text;")
        try await store.clear()
        try await cache.clear()
        frameReader.release()
        textReader.release()

        let earlier = try SQLiteStoreFiles.killedAppCopy(of: directory)
        defer { try? FileManager.default.removeItem(at: earlier) }
        let earlierFramesURL = earlier.appendingPathComponent("frames.sqlite")
        let earlierTextURL = earlier.appendingPathComponent("text_cache.sqlite")
        XCTAssertNotNil(try SQLiteStoreFiles.text(FrameDatabase.pendingCleanupQuery, databaseURL: earlierFramesURL))
        XCTAssertNotNil(try SQLiteStoreFiles.text(TextCache.pendingCleanupQuery, databaseURL: earlierTextURL))
        XCTAssertFalse(SQLiteStoreFiles.filesContaining(marker, databaseURL: earlierFramesURL).isEmpty)
        XCTAssertFalse(SQLiteStoreFiles.filesContaining(marker, databaseURL: earlierTextURL).isEmpty)

        await PendingHistoryCleanup.run(in: earlier, usesPrefixIndex: false, retryInterval: .milliseconds(50))

        XCTAssertNil(try SQLiteStoreFiles.text(FrameDatabase.pendingCleanupQuery, databaseURL: earlierFramesURL))
        XCTAssertNil(try SQLiteStoreFiles.text(TextCache.pendingCleanupQuery, databaseURL: earlierTextURL))
        XCTAssertEqual(SQLiteStoreFiles.filesContaining(marker, databaseURL: earlierFramesURL), [])
        XCTAssertEqual(SQLiteStoreFiles.filesContaining(marker, databaseURL: earlierTextURL), [])
    }

    /// Watch on its own keeps no history, so a Mac that never ran Rewind
    /// gets no store from it.
    func testWatchOnlyLaunchWithoutHistoryCreatesNoStore() async {
        await PendingHistoryCleanup.run(in: directory, usesPrefixIndex: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}
