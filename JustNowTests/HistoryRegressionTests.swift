import Foundation
import Observation
import XCTest
@testable import JustNow

@MainActor
final class HistoryRegressionTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    private let session = UUID()
    private let displays = [UUID(), UUID()]
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func buffer() async throws -> FrameBuffer {
        try await FrameBuffer(
            retentionPolicy: .default24Hours, storageDirectory: directory,
            diagnosticsLog: nil, historyStorageMode: .allDisk
        )
    }

    private func row(
        _ start: Int, end: Int? = nil, id: UUID = UUID(), payload: UUID = UUID(),
        display: UUID? = nil, hash: UInt64 = 1
    ) -> TimelineEntry {
        let date = epoch.addingTimeInterval(Double(start))
        return TimelineEntry(
            span: TimelineSpan(
                id: id, frameID: payload, sessionID: session, startedAt: date,
                observedThroughAt: epoch.addingTimeInterval(Double(end ?? start)),
                observationCount: 1, displayID: display, displayName: nil
            ),
            frame: StoredFrame(id: payload, timestamp: date, hash: hash, displayID: display, displayName: nil)
        )
    }

    func testIndexedNavigationMatchesScalarIncludingSharedEndpoints() {
        let rows = (0..<40).map { row($0 * 3, end: $0 * 3 + ($0 % 4)) }
        var irregular = rows
        irregular[4] = row(1, end: 20, id: rows[1].id)
        for entries in [rows, irregular, Array(rows.reversed()), Array(rows.prefix(4))] {
            let index = IndexedTimeline(entries)
            for step in -2...245 {
                let time = epoch.addingTimeInterval(Double(step) / 2)
                let expected = resolveTimelineSelection(entries: entries, target: time)
                XCTAssertEqual(index.nearest(time), expected)
                for direction in [false, true] {
                    XCTAssertEqual(
                        index.adjacent(excluding: expected?.spanID, from: time, rewinding: direction),
                        adjacentTimelineSelection(
                            in: entries, excludingSpanID: expected?.spanID, from: time, rewinding: direction
                        )
                    )
                }
            }
        }
    }

    func testTrackedSearchSelectionSurvivesArrayWritebackAndReplacement() async throws {
        let rows = (0..<32).map { row($0) }
        let model = OverlayViewModel(
            timelineEntries: rows, frameBuffer: try await buffer(), recentTimelineWindow: 300,
            rewindHistoryOption: .twentyFourHours, availableDisplays: [], activeDisplay: nil,
            primaryDisplayID: nil, onDismiss: {}, onOpenSettings: {}
        )
        model.isSearching = true
        model.searchQuery = "example"
        model.searchResults = rows
        model.selectedIndex = 7
        let key = model.selectedFramePrefetchKey
        XCTAssertEqual(key, timelinePrefetchProjectionKey(
            entries: rows, selectedSpanID: rows[7].id, radius: 3
        ))
        let changed = expectation(description: "Warm selection invalidated")
        withObservationTracking {
            XCTAssertEqual(model.selectedIndex, 7)
            XCTAssertEqual(model.currentEntry, rows[7])
        } onChange: {
            changed.fulfill()
        }
        model.searchResults.swapAt(7, 22)
        await fulfillment(of: [changed], timeout: 1)
        XCTAssertEqual(model.selectedIndex, 22)
        XCTAssertNotEqual(model.selectedFramePrefetchKey, key)
        var replacement = rows
        replacement[7] = row(7)
        model.searchResults = replacement
        XCTAssertNil(model.currentEntry)
        XCTAssertEqual(model.selectedIndex, 0)
        XCTAssertEqual(model.selectedFramePrefetchKey, "none|32")
        model.searchResults[18] = rows[7]
        model.searchResults[3] = row(3, id: rows[7].id)
        XCTAssertEqual(model.selectedIndex, 3)
        XCTAssertEqual(model.currentEntry, model.searchResults[3])
        model.clearSearch()
        XCTAssertEqual(model.currentEntry, rows.last)
    }

    func testRapidReversalRejectsLatePreviewAndCancelledFallback() async {
        var order = FramePresentationOrder()
        let first = order.nextRequest()
        let reversed = order.nextRequest()
        let latest = order.nextRequest()
        XCTAssertTrue(order.accept(latest, isPreview: false))
        XCTAssertFalse(order.accept(reversed, isPreview: true))
        XCTAssertFalse(order.accept(first, isPreview: true))
        XCTAssertTrue(order.accept(latest, isPreview: true))
        let next = order.nextRequest()
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return order.accept(next, isPreview: false)
        }
        let accepted = await cancelled.value
        XCTAssertFalse(accepted)
        XCTAssertFalse(order.hasPresented(next))
        XCTAssertFalse(order.accept(latest, isPreview: false))
    }

    func testIncrementalProjectionMatchesStableRebuildAfterEveryMutation() async throws {
        let buffer = try await buffer()
        let first = row(1, display: displays[0])
        let second = row(1, display: displays[1])
        let shared = row(2, payload: first.frame.id, display: displays[0])
        let extensionRow = row(1, end: 4, id: first.id, payload: first.frame.id, display: displays[0])
        let changes = [
            [first], [second], [shared], [extensionRow], [row(4)], [row(0)],
            [row(1, end: 4, id: second.id, payload: second.frame.id, display: displays[1])],
            [row(0, end: 2, id: first.id)], [row(5), row(3)], [row(6)]
        ]
        var persisted: [TimelineEntry] = []
        for batch in changes {
            var effects = FrameRepositoryEffects.empty
            effects.timelineUpserts = batch
            await buffer.applyRepositoryMaintenance(.init(
                effects: effects, bytesBefore: 0, bytesAfter: 0, targetBytes: 0
            ))
            for entry in batch {
                if let i = persisted.firstIndex(where: { $0.id == entry.id }) {
                    persisted[i] = entry
                } else {
                    persisted.append(entry)
                }
            }
            XCTAssertEqual(buffer.getTimelineEntries(), persisted.sorted { $0.span.startedAt < $1.span.startedAt })
            let expected = persisted.sorted { $0.span.observedThroughAt < $1.span.observedThroughAt }
            XCTAssertEqual(buffer.getFrames().map(\.id), expected.map(\.frame.id))
            XCTAssertEqual(buffer.getFrames().map(\.timestamp), expected.map(\.span.observedThroughAt))
            XCTAssertTrue(buffer.containsFrame(id: shared.frame.id))
        }
    }

    func testFilteringKeepsIndependentLegacyChainAndFoundationCutoff() async throws {
        let buffer = try await buffer()
        let display = displays[0]
        let rows = [
            row(0, end: 2, display: display), row(2), row(3, display: display),
            row(4, hash: 0), row(5), row(6, display: display), row(7, display: displays[1])
        ]
        let now = epoch.addingTimeInterval(10)
        let filtered = buffer.filteredTimelineEntries(
            from: rows, recentWindow: 0, maximumAge: 8, displayID: display,
            includeLegacyFrames: true, now: now
        )
        XCTAssertEqual(filtered, [rows[0], rows[1], rows[3], rows[4]])
        for age: Double in [0, 3, 20, .nan] {
            let cutoff = now.addingTimeInterval(-age)
            let output = buffer.filteredTimelineEntries(from: rows, maximumAge: age, now: now)
            XCTAssertEqual(output, rows.filter { $0.span.observedThroughAt >= cutoff })
        }
        XCTAssertTrue(buffer.filteredTimelineEntries(from: rows, displayID: UUID()).isEmpty)
    }

    func testInvalidRetentionInputVetoesEntirePlan() {
        let expired = row(0)
        let now = epoch.addingTimeInterval(100)
        let manager = RetentionManager(policy: .init(tiers: []))
        XCTAssertEqual(manager.spansToPrune(entries: [expired], currentTime: now), [expired.id])
        for value: Double in [.nan, .infinity, -.infinity] {
            let bad = Date(timeIntervalSince1970: value)
            let badFrame = StoredFrame(id: UUID(), timestamp: bad, hash: 1, displayID: nil, displayName: nil)
            let invalid = TimelineEntry(span: expired.span, frame: badFrame)
            XCTAssertNil(manager.spansToPrune(entries: [expired, invalid], currentTime: now))
            XCTAssertNil(manager.spansToPrune(entries: [expired], currentTime: bad))
            XCTAssertTrue(manager.framesToPrune(frames: [expired.frame, badFrame], currentTime: now).isEmpty)
            let policy = RetentionPolicy(tiers: [.init(maxAge: value, minimumSpacing: 0)])
            XCTAssertNil(RetentionManager(policy: policy).spansToPrune(entries: [expired], currentTime: now))
        }
        XCTAssertNil(manager.spansToPrune(entries: [expired, row(5, end: 4)], currentTime: now))
    }

    func testRetentionMatchesKeptIDReferenceWithRepeatsAndClockRollback() {
        let ids = (0..<113).map { _ in UUID() }
        let entries = (0..<512).map { i in
            row(i, id: ids[i % ids.count], display: displays[i % 2])
        }
        for spacing: Double in [0, 1, 10, 100] {
            let manager = RetentionManager(policy: .init(tiers: [.init(maxAge: 100, minimumSpacing: spacing)]))
            for offset in [0, 500, 611, 700] {
                let now = epoch.addingTimeInterval(Double(offset))
                var last: [UUID?: Date] = [:]
                var kept: Set<UUID> = []
                for entry in entries {
                    let time = entry.span.observedThroughAt
                    guard now.timeIntervalSince(time) <= 100 else { continue }
                    if let previous = last[entry.span.displayID], time.timeIntervalSince(previous) < spacing {
                        continue
                    }
                    kept.insert(entry.id)
                    last[entry.span.displayID] = time
                }
                XCTAssertEqual(
                    manager.spansToPrune(entries: Array(entries.reversed()), currentTime: now),
                    Set(ids).subtracting(kept)
                )
            }
        }
    }
}
