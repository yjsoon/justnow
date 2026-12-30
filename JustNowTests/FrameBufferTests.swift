import CoreGraphics
import Foundation
import SQLite3
import XCTest
@testable import JustNow

private enum FrameRepositoryProbeError: Error {
    case beginFailed
    case clearFailed
    case endFailed
    case sessionMismatch
}

@MainActor
final class FrameBufferTests: XCTestCase {
    private final class InMemoryDiagnosticsLog: DiagnosticsLogSink {
        private(set) var entries: [(category: String, message: String)] = []

        func log(_ category: String, _ message: String) {
            entries.append((category, message))
        }
    }

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FrameBufferTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func makeBuffer(
        diagnosticsLog: DiagnosticsLogSink? = nil
    ) async throws -> FrameBuffer {
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: diagnosticsLog,
            historyStorageMode: .allDisk
        )
        try await buffer.beginCaptureSession(at: Date(timeIntervalSince1970: 0))
        return buffer
    }

    func testPressureWaitsForAdmittedIngestBeforeMaintenanceReconciliation() async throws {
        let image = try makeStructuredImage(seed: 900)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("export.jpg"),
            suspendFirstSave: true
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: .hybridRAM(byteCap: 64),
            jpegEncoder: FrameJPEGEncoder { _, _ in Data(repeating: 7, count: 16) }
        )
        try await buffer.beginCaptureSession(at: Date(timeIntervalSince1970: 0))
        buffer.addFrame(image, timestamp: Date(), display: nil)
        await repository.waitForSaveInvocation(count: 1)

        var pressureFinished = false
        let pressure = Task { @MainActor in
            _ = await buffer.respondToMemoryPressure(.critical)
            pressureFinished = true
        }
        await Task.yield()
        XCTAssertFalse(pressureFinished)

        await repository.resumeSuspendedSave()
        await pressure.value
        XCTAssertTrue(pressureFinished)
        XCTAssertEqual(buffer.getTimelineEntries().count, 1)
    }

    private let previewBounds = CGSize(width: 32, height: 32)

    func testPreviewIsDecodedToFitItsBoundsWhileFullImageKeepsSourcePixels() async throws {
        let image = try XCTUnwrap(TestImageFactory.makeImage(width: 400, height: 100) { x, _ in
            x < 200 ? (240, 20, 20) : (20, 20, 240)
        })
        let frame = StoredFrame(id: UUID(), timestamp: Date(), hash: 1, displayID: nil, displayName: nil)
        let repository = FrameRepositoryProbe(
            frames: [frame],
            image: image,
            exportedURL: directory.appendingPathComponent("export.jpg")
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )

        // Width-limited: 400x100 into 150x150 keeps the 4:1 aspect.
        let preview = try await buffer.getPreviewImage(
            for: frame,
            fittingPixelSize: CGSize(width: 150, height: 150)
        )
        XCTAssertEqual(preview.width, 150)
        XCTAssertEqual(preview.height, 38)
        // Larger bounds never upscale.
        let unscaled = try await buffer.getPreviewImage(
            for: frame,
            fittingPixelSize: CGSize(width: 1_000, height: 1_000)
        )
        XCTAssertEqual(unscaled.width, 400)
        XCTAssertEqual(unscaled.height, 100)
        // Text grab, crops and OCR need source pixels, not the preview.
        let full = try await buffer.getFullImage(for: frame)
        XCTAssertEqual(full.width, 400)
        XCTAssertEqual(full.height, 100)
    }

    func testCriticalPressureClearsDecodedCacheWithoutFlushingOrWritingTextCache() async throws {
        let image = try makeStructuredImage(seed: 901)
        let frame = StoredFrame(
            id: UUID(),
            timestamp: Date(timeIntervalSince1970: 1),
            hash: 1,
            displayID: nil,
            displayName: nil
        )
        let repository = FrameRepositoryProbe(
            frames: [frame],
            image: image,
            exportedURL: directory.appendingPathComponent("export.jpg")
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        let baselineTextWrites = await buffer.textCache.mutationTransactionCountForTesting()

        _ = try await buffer.getPreviewImage(for: frame, fittingPixelSize: previewBounds)
        _ = try await buffer.getPreviewImage(for: frame, fittingPixelSize: previewBounds)
        let initialFullImageRequests = await repository.fullImageRequests()
        XCTAssertEqual(initialFullImageRequests.count, 1)

        _ = await buffer.respondToMemoryPressure(.critical)
        _ = try await buffer.getPreviewImage(for: frame, fittingPixelSize: previewBounds)

        let finalTextWrites = await buffer.textCache.mutationTransactionCountForTesting()
        let fullImageRequests = await repository.fullImageRequests()
        let flushInvocations = await repository.flushInvocationCount()
        XCTAssertEqual(fullImageRequests.count, 2)
        XCTAssertEqual(flushInvocations, 0)
        XCTAssertEqual(finalTextWrites, baselineTextWrites)
    }

    func testCriticalPressurePreventsSuspendedDecodeFromRepopulatingCache() async throws {
        let image = try makeStructuredImage(seed: 905)
        let frame = StoredFrame(
            id: UUID(),
            timestamp: Date(),
            hash: 905,
            displayID: nil,
            displayName: nil
        )
        let repository = FrameRepositoryProbe(
            frames: [frame],
            image: image,
            exportedURL: directory.appendingPathComponent("export.jpg"),
            suspendFirstFullImage: true
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )

        let firstLoad = Task { @MainActor in
            try? await buffer.getPreviewImage(for: frame, fittingPixelSize: previewBounds)
        }
        await repository.waitForFullImageInvocation()
        _ = await buffer.respondToMemoryPressure(.critical)
        await repository.resumeSuspendedFullImage()
        let cancelledLoad = await firstLoad.value
        XCTAssertNil(cancelledLoad, "Pressure must cancel the in-flight preview")
        let requestsBeforeReload = await repository.fullImageRequests()
        XCTAssertEqual(requestsBeforeReload, [frame.id], "A load cancelled by pressure must not be retried")

        _ = try await buffer.getPreviewImage(for: frame, fittingPixelSize: previewBounds)
        let requests = await repository.fullImageRequests()
        XCTAssertEqual(requests, [frame.id, frame.id])
    }

    func testCriticalPressureStopsPrefetchFromRefillingCache() async throws {
        let image = try makeStructuredImage(seed: 906)
        let frames = (0..<3).map { index in
            StoredFrame(
                id: UUID(),
                timestamp: Date(timeIntervalSince1970: TimeInterval(index)),
                hash: UInt64(906 + index),
                displayID: nil,
                displayName: nil
            )
        }
        let repository = FrameRepositoryProbe(
            frames: frames,
            image: image,
            exportedURL: directory.appendingPathComponent("export.jpg"),
            suspendFirstFullImage: true
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )

        let prefetch = Task {
            await buffer.prefetchPreviewImages(for: frames, keeping: nil, fittingPixelSize: previewBounds)
        }
        await repository.waitForFullImageInvocation()
        _ = await buffer.respondToMemoryPressure(.critical)
        await repository.resumeSuspendedFullImage()
        await prefetch.value

        let requests = await repository.fullImageRequests()
        XCTAssertEqual(requests, [frames[0].id], "Prefetch must stop once pressure invalidates the cache")
    }

    func testSuspendedPressureEffectsReturningAfterSuccessfulClearAreDiscarded() async throws {
        let image = try makeStructuredImage(seed: 902)
        let staleEntry = makeTimelineEntry(at: Date(), hash: 902)
        let maintenance = FrameRepositoryMaintenanceResult(
            effects: FrameRepositoryEffects(
                timelineUpserts: [staleEntry],
                invalidation: .none,
                newlyDurableEntries: [],
                persistenceEvents: []
            ),
            bytesBefore: 16,
            bytesAfter: 0,
            targetBytes: 0
        )
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("export.jpg"),
            suspendFirstPressure: true,
            pressureResult: maintenance
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        try await buffer.beginCaptureSession()

        let pressure = Task { @MainActor in
            await buffer.respondToMemoryPressure(.critical)
        }
        await repository.waitForPressureInvocation()
        try await buffer.clear()
        await repository.resumeSuspendedPressure()
        _ = await pressure.value

        XCTAssertTrue(buffer.getTimelineEntries().isEmpty)
        XCTAssertFalse(buffer.containsFrame(id: staleEntry.frame.id))
    }

    func testFailedClearDoesNotFenceSuspendedPressureEffects() async throws {
        let image = try makeStructuredImage(seed: 903)
        let recoveredEntry = makeTimelineEntry(at: Date(), hash: 903)
        let maintenance = FrameRepositoryMaintenanceResult(
            effects: FrameRepositoryEffects(
                timelineUpserts: [recoveredEntry],
                invalidation: .none,
                newlyDurableEntries: [],
                persistenceEvents: []
            ),
            bytesBefore: 16,
            bytesAfter: 0,
            targetBytes: 0
        )
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("export.jpg"),
            suspendFirstPressure: true,
            clearFailures: 1,
            pressureResult: maintenance
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        try await buffer.beginCaptureSession()

        let pressure = Task { @MainActor in
            await buffer.respondToMemoryPressure(.warning)
        }
        await repository.waitForPressureInvocation()
        do {
            try await buffer.clear()
            XCTFail("Expected the injected pre-commit clear failure")
        } catch FrameRepositoryProbeError.clearFailed {
            // The repository did not commit the reset, so the old epoch lives.
        }
        await repository.resumeSuspendedPressure()
        _ = await pressure.value

        XCTAssertEqual(buffer.getTimelineEntries(), [recoveredEntry])
    }

    func testSuspendedLeaseMaintenanceReturningAfterClearCannotRestoreFallback() async throws {
        let image = try makeStructuredImage(seed: 904)
        let staleEntry = makeTimelineEntry(at: Date(), hash: 904)
        let maintenance = FrameRepositoryMaintenanceResult(
            effects: FrameRepositoryEffects(
                timelineUpserts: [staleEntry],
                invalidation: .none,
                newlyDurableEntries: [],
                persistenceEvents: []
            ),
            bytesBefore: 16,
            bytesAfter: 0,
            targetBytes: 0
        )
        let lease = BlockingMaintenancePayloadLease(result: maintenance)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("export.jpg")
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        try await buffer.beginCaptureSession()

        let release = Task { @MainActor in
            await buffer.releasePayloadLease(lease)
        }
        await lease.waitUntilReleaseRequested()
        try await buffer.clear()
        await lease.permitRelease()
        _ = await release.value

        XCTAssertTrue(buffer.getTimelineEntries().isEmpty)
        XCTAssertFalse(buffer.containsFrame(id: staleEntry.frame.id))
    }

    func testHybridAdmissionEvaluatesEveryCaptureBeforeCadenceFiltering() async throws {
        let image = try makeStructuredImage(seed: 701)
        let store = try FrameStore(directory: directory)
        let repository = HybridFrameRepository(frameStore: store, byteCap: 64)
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: .hybridRAM(byteCap: 64),
            jpegEncoder: FrameJPEGEncoder { _, _ in Data(repeating: 7, count: 16) }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)

        await buffer.addFrameSync(image, timestamp: base, display: nil)
        await buffer.addFrameSync(image, timestamp: base.addingTimeInterval(0.01), display: nil)

        let entries = buffer.getTimelineEntries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.span.observationCount, 2)
        let statistics = await buffer.storageStatistics()
        XCTAssertEqual(statistics.durableFrameCount, 1)
        XCTAssertGreaterThan(statistics.durableJPEGPayloadBytes, 0)
        XCTAssertEqual(statistics.volatileObservationCount, 2)
    }

    func testHybridUnchangedPixelsReuseEachDisplaysJPEGAndAnyPixelChangeIsEncoded() async throws {
        func screen(changedPixel: (x: Int, y: Int)? = nil) throws -> CGImage {
            try XCTUnwrap(TestImageFactory.makeImage(width: 70, height: 40) { x, y in
                if let changedPixel, changedPixel == (x, y) { return (201, 13, 77) }
                return (UInt8(x * 3 % 256), UInt8(y * 5 % 256), UInt8((x ^ y) % 256))
            })
        }
        let encoder = SequencedJPEGEncoderProbe(data: (1...8).map { Data(repeating: UInt8($0), count: 16) })
        let store = try FrameStore(directory: directory)
        let repository = HybridFrameRepository(frameStore: store, byteCap: 1_000)
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: .hybridRAM(byteCap: 1_000),
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoder.encode(image: image, quality: quality)
            }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)
        let first = DisplayInfo(id: UUID(), displayID: 1, name: "First")
        let second = DisplayInfo(id: UUID(), displayID: 2, name: "Second")

        // Each capture is a new image, as from ScreenCaptureKit. Interleaved
        // displays must not overwrite each other's previous frame.
        await buffer.addFrameSync(try screen(), timestamp: base, display: first)
        await buffer.addFrameSync(try screen(), timestamp: base.addingTimeInterval(0.1), display: second)
        await buffer.addFrameSync(try screen(), timestamp: base.addingTimeInterval(0.25), display: first)
        await buffer.addFrameSync(try screen(), timestamp: base.addingTimeInterval(0.35), display: second)
        XCTAssertEqual(encoder.invocationCount, 2)

        await buffer.addFrameSync(
            try screen(changedPixel: (x: 67, y: 21)),
            timestamp: base.addingTimeInterval(0.5),
            display: first
        )
        XCTAssertEqual(encoder.invocationCount, 3, "A single changed pixel must be encoded and stored")

        let entries = buffer.getTimelineEntries()
        let firstSpans = entries.filter { $0.span.displayID == first.id }
        let secondSpans = entries.filter { $0.span.displayID == second.id }
        XCTAssertEqual(firstSpans.map(\.span.observationCount).sorted(), [1, 2])
        XCTAssertEqual(secondSpans.map(\.span.observationCount), [2])

        // Pressure and the end of a session drop the retained captures, so
        // the next one encodes again.
        _ = await buffer.respondToMemoryPressure(.warning)
        await buffer.addFrameSync(try screen(), timestamp: base.addingTimeInterval(0.6), display: second)
        await buffer.addFrameSync(try screen(), timestamp: base.addingTimeInterval(0.7), display: second)
        XCTAssertEqual(encoder.invocationCount, 4)
        try await buffer.endCaptureSession(reason: .paused)
        try await buffer.beginCaptureSession(at: base.addingTimeInterval(1))
        await buffer.addFrameSync(try screen(), timestamp: base.addingTimeInterval(1.1), display: second)
        XCTAssertEqual(encoder.invocationCount, 5)
    }

    func testAllDiskEncodesEveryAdmittedCaptureEvenWhenUnchanged() async throws {
        let jpeg = try XCTUnwrap(ImageEncoder.jpegData(from: try makeStructuredImage(seed: 711), quality: 0.8))
        let encoder = SequencedJPEGEncoderProbe(data: [jpeg])
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            historyStorageMode: .allDisk,
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoder.encode(image: image, quality: quality)
            }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)
        let spacing = DuplicateFramePolicy.standard.minimumSpacing + 1

        await buffer.addFrameSync(try makeStructuredImage(seed: 711), timestamp: base, display: nil)
        await buffer.addFrameSync(
            try makeStructuredImage(seed: 711),
            timestamp: base.addingTimeInterval(spacing),
            display: nil
        )

        XCTAssertEqual(encoder.invocationCount, 2)
    }

    func testHybridExactDuplicatesAvoidDurableAndTextCacheWritesBetweenAnchors() async throws {
        let firstImage = try makeStructuredImage(seed: 702)
        let secondImage = firstImage
        let firstJPEG = try XCTUnwrap(ImageEncoder.jpegData(from: firstImage, quality: 0.8))
        let secondJPEG = try XCTUnwrap(ImageEncoder.jpegData(from: secondImage, quality: 0.6))
        let encoder = SequencedJPEGEncoderProbe(data: [firstJPEG, secondJPEG, secondJPEG])
        let store = try FrameStore(directory: directory)
        let durable = HybridDurableRepositoryProbe(
            base: DiskFrameRepository(frameStore: store)
        )
        let repository = HybridFrameRepository(
            durableRepository: durable,
            byteCap: max(firstJPEG.count, secondJPEG.count)
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: .hybridRAM(byteCap: max(firstJPEG.count, secondJPEG.count)),
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoder.encode(image: image, quality: quality)
            }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)
        let baselineTextTransactions = await buffer.textCache.mutationTransactionCountForTesting()
        let baselineDatabaseFiles = try sqliteFileNames(in: directory, baseName: "frames.sqlite")
        await durable.resetMutationCallCounts()

        // The second distinct payload evicts the first under this one-payload
        // cap; the third capture exactly extends the second in RAM.
        await buffer.addFrameSync(firstImage, timestamp: base, display: nil)
        await buffer.addFrameSync(secondImage, timestamp: base.addingTimeInterval(0.5), display: nil)
        await buffer.addFrameSync(secondImage, timestamp: base.addingTimeInterval(0.75), display: nil)

        let durableMutationCalls = await durable.capturedMutationCallCounts()
        XCTAssertEqual(durableMutationCalls.promoteVolatileEntry, 1)
        XCTAssertEqual(durableMutationCalls.checkpointPromotedSpan, 0)
        XCTAssertEqual(durableMutationCalls.recordEncodedCapture, 0)

        let databaseURL = directory.appendingPathComponent("frames.sqlite")
        XCTAssertEqual(try readSQLiteDouble(databaseURL: databaseURL, sql: "SELECT COUNT(*) FROM frames;"), 1)
        XCTAssertEqual(try readSQLiteDouble(databaseURL: databaseURL, sql: "SELECT COUNT(*) FROM frame_spans;"), 1)
        let frameFiles = try FileManager.default.contentsOfDirectory(
            at: directory.appendingPathComponent("frames", isDirectory: true),
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(frameFiles.filter { $0.pathExtension == "jpg" }.count, 1)
        // Session begin accounts for the SQLite/WAL/SHM files in this baseline;
        // RAM captures must not introduce another durable file category.
        XCTAssertEqual(try sqliteFileNames(in: directory, baseName: "frames.sqlite"), baselineDatabaseFiles)
        let finalTextTransactions = await buffer.textCache.mutationTransactionCountForTesting()
        XCTAssertEqual(finalTextTransactions, baselineTextTransactions)
        let statistics = await buffer.storageStatistics()
        XCTAssertEqual(statistics.frameCount, 2)
        XCTAssertEqual(statistics.durableFrameCount, 1)
        XCTAssertEqual(statistics.volatileFrameCount, 1)
        XCTAssertEqual(statistics.volatileObservationCount, 2)
    }

    func testHybridDoesNotCoalesceWithOlderNonActivePayload() async throws {
        let image = try makeStructuredImage(seed: 703)
        let a = Data([1])
        let b = Data([2])
        let encoder = SequencedJPEGEncoderProbe(data: [a, b, a])
        let store = try FrameStore(directory: directory)
        let repository = HybridFrameRepository(frameStore: store, byteCap: 1_000)
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: .hybridRAM(byteCap: 1_000),
            jpegEncoder: FrameJPEGEncoder { source, quality in
                encoder.encode(image: source, quality: quality)
            }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)

        await buffer.addFrameSync(image, timestamp: base, display: nil)
        await buffer.addFrameSync(image, timestamp: base.addingTimeInterval(0.5), display: nil)
        await buffer.addFrameSync(image, timestamp: base.addingTimeInterval(0.75), display: nil)

        // A→B→A: the third capture matches an older payload, not the active
        // one, so it must start a new span instead of extending the first.
        XCTAssertEqual(buffer.getTimelineEntries().count, 3)
    }

    func testHybridEvictionInvalidatesTimelineDecodedCacheWithoutOCRWrites() async throws {
        let firstImage = try makeStructuredImage(seed: 704)
        let secondImage = try makeStructuredImage(seed: 705)
        let firstJPEG = try XCTUnwrap(ImageEncoder.jpegData(from: firstImage, quality: 0.8))
        let secondJPEG = try XCTUnwrap(ImageEncoder.jpegData(from: secondImage, quality: 0.8))
        let encoder = SequencedJPEGEncoderProbe(data: [firstJPEG, secondJPEG])
        let store = try FrameStore(directory: directory)
        let repository = HybridFrameRepository(
            frameStore: store,
            byteCap: max(firstJPEG.count, secondJPEG.count)
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: .hybridRAM(byteCap: max(firstJPEG.count, secondJPEG.count)),
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoder.encode(image: image, quality: quality)
            }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)
        await buffer.addFrameSync(firstImage, timestamp: base, display: nil)
        let firstEntry = try XCTUnwrap(buffer.getTimelineEntries().first)
        _ = try await buffer.getFullImage(for: firstEntry.frame)
        let baselineTextTransactions = await buffer.textCache.mutationTransactionCountForTesting()

        await buffer.addFrameSync(secondImage, timestamp: base.addingTimeInterval(1), display: nil)

        let retainedEntries = buffer.getTimelineEntries()
        XCTAssertEqual(retainedEntries.count, 2)
        XCTAssertTrue(retainedEntries.contains { $0.span.id == firstEntry.span.id })
        XCTAssertTrue(buffer.containsFrame(id: firstEntry.frame.id))
        XCTAssertEqual(buffer.getFrames().map(\.id), retainedEntries.map(\.frame.id))
        _ = try await buffer.getFullImage(for: firstEntry.frame)
        let finalTextTransactions = await buffer.textCache.mutationTransactionCountForTesting()
        XCTAssertEqual(finalTextTransactions, baselineTextTransactions)
        let searchStatus = await buffer.searchIndexStatus()
        XCTAssertEqual(searchStatus.totalFrames, 2)
        XCTAssertEqual(searchStatus.indexedFrames, 0)
        XCTAssertEqual(searchStatus.queuedFrames, 0)
        XCTAssertEqual(searchStatus.indexingFrames, 0)
        XCTAssertEqual(searchStatus.activeWorkFrames, 0)
    }

    func testSearchIndexStatusReportsQueuedAndInFlightWorkSeparatelyFromCoverage() {
        let idlePartialHistory = SearchIndexStatus(
            totalFrames: 2,
            indexedFrames: 1,
            queuedFrames: 0,
            indexingFrames: 0
        )
        XCTAssertEqual(idlePartialHistory.activeWorkFrames, 0)
        XCTAssertNil(SearchBarView.indexingStatus(for: idlePartialHistory))

        let activeOCR = SearchIndexStatus(
            totalFrames: 2,
            indexedFrames: 1,
            queuedFrames: 0,
            indexingFrames: 1
        )
        XCTAssertEqual(activeOCR.activeWorkFrames, 1)
        XCTAssertEqual(SearchBarView.indexingStatus(for: activeOCR), "Indexing 1 recent frame…")

        let queuedAndActiveOCR = SearchIndexStatus(
            totalFrames: 5,
            indexedFrames: 1,
            queuedFrames: 3,
            indexingFrames: 1
        )
        XCTAssertEqual(queuedAndActiveOCR.activeWorkFrames, 4)
        XCTAssertEqual(SearchBarView.indexingStatus(for: queuedAndActiveOCR), "Indexing 4 recent frames…")
    }

    func testSearchIndexStatusKeepsInFlightWorkAcrossDisabledAndReplacementOCRTasks() async throws {
        let gate = BlockingOCRIndexGate()
        defer {
            Task { await gate.releaseAll() }
        }
        let worker = OCRIndexingWorker(
            dependencies: OCRIndexingWorkerDependencies(
                hasCachedText: { _ in false },
                indexFrame: { frame in
                    await gate.waitForRelease()
                    return OCRIndexedFrame(frame: frame, text: "indexed")
                }
            )
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            historyStorageMode: .allDisk,
            ocrIndexingWorker: worker
        )
        try await buffer.beginCaptureSession(at: Date())
        await buffer.addFrameSync(try makeStructuredImage(seed: 706), timestamp: Date(), display: nil)

        let policy = OCRIndexingPolicy(
            isEnabled: true,
            minimumInterval: 0,
            maxQueueDepth: 2,
            maxFrameAge: 60,
            concurrentJobs: 1
        )
        buffer.updateOCRIndexingPolicy(policy)
        await gate.waitUntilStarted(count: 1)

        let firstInFlight = await buffer.searchIndexStatus()
        XCTAssertEqual(firstInFlight.queuedFrames, 0)
        XCTAssertEqual(firstInFlight.indexingFrames, 1)
        XCTAssertEqual(firstInFlight.activeWorkFrames, 1)

        // Disabling cancels and clears queued work, but the worker may still
        // be executing. Re-enabling starts a replacement without allowing the
        // stale task to erase the replacement's in-flight count.
        buffer.updateOCRIndexingPolicy(.disabled)
        let disabledWhileInFlight = await buffer.searchIndexStatus()
        XCTAssertEqual(disabledWhileInFlight.indexingFrames, 1)
        buffer.updateOCRIndexingPolicy(policy)
        await gate.waitUntilStarted(count: 2)
        let replacementInFlight = await buffer.searchIndexStatus()
        XCTAssertEqual(replacementInFlight.indexingFrames, 2)

        await gate.releaseNext()
        try await waitForSearchIndexStatus(buffer) { $0.indexingFrames == 1 }
        await gate.releaseNext()
        try await waitForSearchIndexStatus(buffer) { $0.activeWorkFrames == 0 }
    }

    func testDurableInsertPromotionAndCheckpointDoNotWriteEmptyTextCacheRows() async throws {
        let image = try makeStructuredImage(seed: 707)

        let allDiskDirectory = directory.appendingPathComponent("AllDisk", isDirectory: true)
        let allDisk = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: allDiskDirectory,
            diagnosticsLog: nil,
            historyStorageMode: .allDisk
        )
        try await allDisk.beginCaptureSession(at: Date())
        let allDiskBaseline = await allDisk.textCache.mutationTransactionCountForTesting()
        await allDisk.addFrameSync(image, timestamp: Date(), display: nil)
        let allDiskFinal = await allDisk.textCache.mutationTransactionCountForTesting()
        XCTAssertEqual(allDiskFinal, allDiskBaseline)

        let firstJPEG = Data([1])
        let secondJPEG = Data([2])
        let encoder = SequencedJPEGEncoderProbe(
            data: [firstJPEG, secondJPEG, secondJPEG, secondJPEG]
        )
        let hybridDirectory = directory.appendingPathComponent("Hybrid", isDirectory: true)
        let store = try FrameStore(directory: hybridDirectory)
        let repository = HybridFrameRepository(frameStore: store, byteCap: 1_000)
        let hybrid = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: hybridDirectory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: .hybridRAM(byteCap: 1_000),
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoder.encode(image: image, quality: quality)
            }
        )
        let base = Date()
        try await hybrid.beginCaptureSession(at: base)
        let hybridBaseline = await hybrid.textCache.mutationTransactionCountForTesting()
        await hybrid.addFrameSync(image, timestamp: base, display: nil)
        await hybrid.addFrameSync(image, timestamp: base.addingTimeInterval(1), display: nil)
        await hybrid.addFrameSync(image, timestamp: base.addingTimeInterval(5), display: nil)
        await hybrid.addFrameSync(image, timestamp: base.addingTimeInterval(35), display: nil)

        let hybridFinal = await hybrid.textCache.mutationTransactionCountForTesting()
        XCTAssertEqual(hybridFinal, hybridBaseline)
        // First anchor plus the ordinary-interval promotion; the 35 s capture
        // checkpoints that promoted span rather than adding another frame.
        let statistics = await hybrid.storageStatistics()
        XCTAssertEqual(statistics.durableFrameCount, 2)
    }

    func testHybridCheckpointAdvancesExistingTextCacheTimestampOnce() async throws {
        let image = try makeStructuredImage(seed: 708)
        let encoder = SequencedJPEGEncoderProbe(data: [Data([1]), Data([2]), Data([2]), Data([2])])
        let store = try FrameStore(directory: directory)
        let repository = HybridFrameRepository(frameStore: store, byteCap: 1_000)
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: .hybridRAM(byteCap: 1_000),
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoder.encode(image: image, quality: quality)
            }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)
        await buffer.addFrameSync(image, timestamp: base, display: nil)
        await buffer.addFrameSync(image, timestamp: base.addingTimeInterval(1), display: nil)
        await buffer.addFrameSync(image, timestamp: base.addingTimeInterval(5), display: nil)
        let promoted = try XCTUnwrap(buffer.getTimelineEntries().last)
        await buffer.textCache.setText(
            "checkpoint recency",
            for: promoted.frame.id,
            timestamp: base.addingTimeInterval(5)
        )
        let baselineWrites = await buffer.textCache.mutationTransactionCountForTesting()

        await buffer.addFrameSync(image, timestamp: base.addingTimeInterval(35), display: nil)

        let finalWrites = await buffer.textCache.mutationTransactionCountForTesting()
        XCTAssertEqual(finalWrites, baselineWrites + 1)
        let hits = try await buffer.textCache.searchFrameIDs(
            matching: "checkpoint",
            since: base.addingTimeInterval(34)
        )
        XCTAssertEqual(hits, [promoted.frame.id])
    }

    func testHybridPromotionAdvancesPreExistingVolatileTextCacheRowOnce() async throws {
        let image = try makeStructuredImage(seed: 709)
        let encoder = SequencedJPEGEncoderProbe(data: [Data([1]), Data([2]), Data([2])])
        let store = try FrameStore(directory: directory)
        let repository = HybridFrameRepository(frameStore: store, byteCap: 1_000)
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: .hybridRAM(byteCap: 1_000),
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoder.encode(image: image, quality: quality)
            }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)
        await buffer.addFrameSync(image, timestamp: base, display: nil)
        await buffer.addFrameSync(image, timestamp: base.addingTimeInterval(1), display: nil)
        let volatile = try XCTUnwrap(buffer.getTimelineEntries().last)
        await buffer.textCache.setText(
            "promotion recency",
            for: volatile.frame.id,
            timestamp: base.addingTimeInterval(1)
        )
        let baselineWrites = await buffer.textCache.mutationTransactionCountForTesting()

        await buffer.addFrameSync(image, timestamp: base.addingTimeInterval(5), display: nil)

        let finalWrites = await buffer.textCache.mutationTransactionCountForTesting()
        XCTAssertEqual(finalWrites, baselineWrites + 1)
        let hits = try await buffer.textCache.searchFrameIDs(
            matching: "promotion",
            since: base.addingTimeInterval(4)
        )
        XCTAssertEqual(hits, [volatile.frame.id])
    }

    // Also witnesses HybridFrameRepository's non-termination close retrying a
    // pending first anchor (see Docs/testing-policy.md).
    func testHybridPostJPEGFailureIsPublishedByLaterSessionCloseWithoutRewritingPayload() async throws {
        let image = try makeStructuredImage(seed: 710)
        let jpeg = try XCTUnwrap(ImageEncoder.jpegData(from: image, quality: 0.8))
        let store = try FrameStore(
            directory: directory,
            promotionPayloadDidWrite: { _ in
                throw HybridDurableRepositoryProbeError.injectedPromotionFailure
            }
        )
        let repository = HybridFrameRepository(frameStore: store, byteCap: jpeg.count + 1)
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: .hybridRAM(byteCap: jpeg.count + 1),
            jpegEncoder: FrameJPEGEncoder { _, _ in jpeg }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)

        await buffer.addFrameSync(image, timestamp: base, display: nil)
        XCTAssertTrue(buffer.getTimelineEntries().isEmpty)
        let framesDirectory = directory.appendingPathComponent("frames", isDirectory: true)
        func jpegFiles() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: framesDirectory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "jpg" && !$0.lastPathComponent.hasSuffix("_thumb.jpg") }
        }
        let orphanedPayloads = try jpegFiles()
        XCTAssertEqual(orphanedPayloads.count, 1)

        try await buffer.endCaptureSession(reason: .sleep)

        XCTAssertEqual(buffer.getTimelineEntries().count, 1)
        XCTAssertEqual(try jpegFiles(), orphanedPayloads, "The retry must reuse the written payload")
        let statistics = await buffer.storageStatistics()
        XCTAssertEqual(statistics.durableFrameCount, 1)
    }

    func testHybridPruneFailureLeavesFrameBufferTimelineAndRAMResolvable() async throws {
        let image = try makeStructuredImage(seed: 706)
        let jpeg = try XCTUnwrap(ImageEncoder.jpegData(from: image, quality: 0.8))
        let store = try FrameStore(directory: directory)
        let durable = HybridDurableRepositoryProbe(base: DiskFrameRepository(frameStore: store))
        let repository = HybridFrameRepository(durableRepository: durable, byteCap: jpeg.count + 1)
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: .hybridRAM(byteCap: jpeg.count + 1),
            jpegEncoder: FrameJPEGEncoder { _, _ in jpeg }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)
        await buffer.addFrameSync(image, timestamp: base, display: nil)
        let entry = try XCTUnwrap(buffer.getTimelineEntries().first)
        await durable.failNextPrune()

        await buffer.updateRetentionPolicy(RetentionPolicy(tiers: []))

        XCTAssertEqual(buffer.getTimelineEntries(), [entry])
        XCTAssertTrue(buffer.containsFrame(id: entry.frame.id))
        let resolved = try await buffer.getFullImage(for: entry.frame)
        XCTAssertEqual(resolved.width, image.width)
    }

    // Also witnesses HybridFrameRepository keeping its session and RAM after a
    // durable clear failure (see Docs/testing-policy.md).
    func testHybridClearFailureRetainsKnownStateAndNextCaptureSucceeds() async throws {
        let image = try makeStructuredImage(seed: 707)
        let encoder = SequencedJPEGEncoderProbe(
            data: [Data(repeating: 1, count: 16), Data(repeating: 2, count: 16)]
        )
        let store = try FrameStore(directory: directory)
        let durable = HybridDurableRepositoryProbe(base: DiskFrameRepository(frameStore: store))
        let repository = HybridFrameRepository(durableRepository: durable, byteCap: 64)
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: .hybridRAM(byteCap: 64),
            jpegEncoder: FrameJPEGEncoder { source, quality in
                encoder.encode(image: source, quality: quality)
            }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)
        await buffer.addFrameSync(image, timestamp: base, display: nil)
        let firstEntry = try XCTUnwrap(buffer.getTimelineEntries().first)
        await durable.failNextClear()

        do {
            try await buffer.clear()
            XCTFail("Expected injected durable clear failure")
        } catch HybridDurableRepositoryProbeError.injectedClearFailure {
            // Repository and buffer retain their pre-clear state.
        }

        XCTAssertEqual(buffer.getTimelineEntries(), [firstEntry])
        await buffer.addFrameSync(image, timestamp: base.addingTimeInterval(1), display: nil)
        XCTAssertEqual(buffer.getTimelineEntries().count, 2)
        XCTAssertTrue(buffer.containsFrame(id: firstEntry.frame.id))
    }

    func testInjectedRepositoryResolvesRequestedPrefetchAndExportByStableID() async throws {
        let first = StoredFrame(
            id: UUID(),
            timestamp: Date(timeIntervalSince1970: 1),
            hash: 1,
            displayID: nil,
            displayName: nil
        )
        let second = StoredFrame(
            id: UUID(),
            timestamp: Date(timeIntervalSince1970: 2),
            hash: 2,
            displayID: UUID(),
            displayName: "External Display"
        )
        let image = try makeStructuredImage(seed: 7)
        let exportedURL = directory.appendingPathComponent("source-neutral-export.jpg")
        let repository = FrameRepositoryProbe(
            frames: [first, second],
            image: image,
            exportedURL: exportedURL
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        try await buffer.beginCaptureSession()

        XCTAssertEqual(buffer.getFrames(), [first, second])

        await buffer.prefetchPreviewImages(for: [second], keeping: nil, fittingPixelSize: previewBounds)
        let fullImageRequests = await repository.fullImageRequests()
        XCTAssertEqual(fullImageRequests, [second.id])

        let resolvedExport = try await buffer.saveFrameToScreenshotsLocation(first)
        XCTAssertEqual(resolvedExport, exportedURL)
        let logicalTimestamp = first.timestamp.addingTimeInterval(12)
        _ = try await buffer.saveFrameToScreenshotsLocation(first, timestamp: logicalTimestamp)
        let exportRequests = await repository.exportRequests()
        XCTAssertEqual(exportRequests.map(\.id), [first.id, first.id])
        XCTAssertEqual(exportRequests.map(\.timestamp), [first.timestamp, logicalTimestamp])

        _ = try await buffer.saveCroppedImageToScreenshotsLocation(image, timestamp: logicalTimestamp)
        let croppedExportTimestamps = await repository.croppedExportTimestamps()
        XCTAssertEqual(croppedExportTimestamps, [logicalTimestamp])

        let ocrDependencies = OCRIndexingWorkerDependencies.live(
            frameRepository: repository,
            textCache: buffer.textCache
        )
        _ = await ocrDependencies.indexFrame(second)
        let ocrImageRequests = await repository.fullImageRequests()
        XCTAssertEqual(ocrImageRequests, [second.id, second.id])
    }

    func testCaptureEncodesOnceOffMainAndSavesTheEncodedPayload() async throws {
        let image = try makeStructuredImage(seed: 8)
        let exactJPEG = Data([0xFF, 0xD8, 0x4A, 0x4E, 0xFF, 0xD9])
        let encoderProbe = JPEGEncoderProbe(data: exactJPEG)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            saveOutcome: .durableFrame
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoderProbe.encode(image: image, quality: quality)
            }
        )
        try await buffer.beginCaptureSession()

        await buffer.addFrameSync(image, timestamp: Date(), display: nil)

        let encodingObservation = encoderProbe.observation()
        XCTAssertEqual(encodingObservation.invocationCount, 1)
        XCTAssertFalse(encodingObservation.ranOnMainThread)

        let saves = await repository.saveRequests()
        let save = try XCTUnwrap(saves.only)
        XCTAssertEqual(save.jpegData, exactJPEG)
        XCTAssertEqual(buffer.getFrames().map(\.id), [save.frame.id])
    }

    func testExactExtensionAdvancesCadenceWithoutAThirdEncode() async throws {
        let firstImage = try makeStructuredImage(seed: 81)
        let changedImage = try makeStructuredImage(seed: 82)
        let exactJPEG = Data([0xFF, 0xD8, 0x11, 0xFF, 0xD9])
        let unexpectedJPEG = Data([0xFF, 0xD8, 0x22, 0xFF, 0xD9])
        let encoderProbe = SequencedJPEGEncoderProbe(data: [exactJPEG, exactJPEG, unexpectedJPEG])
        let repository = FrameRepositoryProbe(
            frames: [],
            image: firstImage,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            saveOutcome: .durableFrame,
            coalesceExactJPEG: true
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoderProbe.encode(image: image, quality: quality)
            }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)

        await buffer.addFrameSync(firstImage, timestamp: base, display: nil)
        await buffer.addFrameSync(
            changedImage,
            timestamp: base.addingTimeInterval(1),
            display: nil
        )
        await buffer.addFrameSync(
            changedImage,
            timestamp: base.addingTimeInterval(1.1),
            display: nil
        )

        XCTAssertEqual(encoderProbe.invocationCount, 2)
        let saves = await repository.saveRequests()
        XCTAssertEqual(saves.count, 2)
        XCTAssertEqual(buffer.frameCount, 1)
        XCTAssertEqual(buffer.getTimelineEntries().first?.span.observationCount, 2)
    }

    func testFirstOCRWriteAfterSpanExtensionUsesCurrentLogicalTimestampForSinceSearch() async throws {
        let firstImage = try makeStructuredImage(seed: 211)
        let extensionImage = try makeStructuredImage(seed: 212)
        let exactJPEG = Data([0xFF, 0xD8, 0x31, 0xFF, 0xD9])
        let encoderProbe = SequencedJPEGEncoderProbe(data: [exactJPEG])
        let repository = FrameRepositoryProbe(
            frames: [],
            image: firstImage,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            coalesceExactJPEG: true
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoderProbe.encode(image: image, quality: quality)
            }
        )
        let base = Date()
        let extendedAt = base.addingTimeInterval(5)
        try await buffer.beginCaptureSession(at: base.addingTimeInterval(-1))

        await buffer.addFrameSync(firstImage, timestamp: base, display: nil)
        let queuedFrame = try XCTUnwrap(buffer.getFrames().first)
        let hadCachedText = await buffer.textCache.hasCachedText(for: queuedFrame.id)
        XCTAssertFalse(hadCachedText)

        await buffer.addFrameSync(extensionImage, timestamp: extendedAt, display: nil)
        XCTAssertEqual(
            try XCTUnwrap(buffer.getFrames().first?.timestamp).timeIntervalSince1970,
            extendedAt.timeIntervalSince1970,
            accuracy: 0.000_001
        )

        let cached = await buffer.cacheOCRTextIfCurrent(
            "first OCR after extension",
            for: queuedFrame
        )
        let recentHits = try await buffer.textCache.searchFrameIDs(
            matching: "first OCR",
            since: base.addingTimeInterval(4)
        )
        XCTAssertTrue(cached)
        XCTAssertEqual(recentHits, [queuedFrame.id])
    }

    func testFirstSearchLayoutWriteAfterSpanExtensionUsesCurrentLogicalTimestamp() async throws {
        let firstImage = try makeStructuredImage(seed: 213)
        let extensionImage = try makeStructuredImage(seed: 214)
        let exactJPEG = Data([0xFF, 0xD8, 0x32, 0xFF, 0xD9])
        let encoderProbe = SequencedJPEGEncoderProbe(data: [exactJPEG])
        let repository = FrameRepositoryProbe(
            frames: [],
            image: firstImage,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            coalesceExactJPEG: true
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoderProbe.encode(image: image, quality: quality)
            }
        )
        let base = Date()
        let extendedAt = base.addingTimeInterval(5)
        try await buffer.beginCaptureSession(at: base.addingTimeInterval(-1))

        await buffer.addFrameSync(firstImage, timestamp: base, display: nil)
        let queuedFrame = try XCTUnwrap(buffer.getFrames().first)
        let missingLayout = await buffer.textCache.getSearchLayout(for: queuedFrame.id)
        XCTAssertNil(missingLayout)

        await buffer.addFrameSync(extensionImage, timestamp: extendedAt, display: nil)
        let layout = SearchTextLayout(
            lines: [
                SearchTextLine(
                    text: "Fresh layout",
                    rect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1),
                    words: []
                )
            ]
        )
        let cached = await buffer.cacheSearchLayoutIfCurrent(layout, for: queuedFrame)
        let restoredLayout = await buffer.textCache.getSearchLayout(for: queuedFrame.id)
        let cachedTimestamp = try readSQLiteDouble(
            databaseURL: directory.appendingPathComponent("text_cache.sqlite"),
            sql:
                """
                SELECT updated_at
                FROM frame_search_layout
                WHERE frame_id = '\(queuedFrame.id.uuidString)';
                """
        )

        XCTAssertTrue(cached)
        XCTAssertEqual(restoredLayout?.lines.first?.text, "Fresh layout")
        XCTAssertEqual(
            cachedTimestamp,
            extendedAt.timeIntervalSince1970,
            accuracy: 0.000_001
        )
    }

    func testCancelledLayoutWriteKeepsSearchDataForExistingFrame() async throws {
        try await assertSuspendedCacheWriteKeepsExistingFrame(writeLayout: true)
    }

    func testCancelledOCRTextWriteKeepsSearchDataForExistingFrame() async throws {
        try await assertSuspendedCacheWriteKeepsExistingFrame(writeLayout: false)
    }

    func testLayoutWriteDuringSharedFramePruneKeepsSearchData() async throws {
        try await assertSuspendedCacheWriteKeepsExistingFrame(writeLayout: true, pruneSharedSpan: true)
    }

    func testOCRTextWriteDuringSharedFramePruneKeepsSearchData() async throws {
        try await assertSuspendedCacheWriteKeepsExistingFrame(writeLayout: false, pruneSharedSpan: true)
    }

    private func assertSuspendedCacheWriteKeepsExistingFrame(
        writeLayout: Bool,
        pruneSharedSpan: Bool = false
    ) async throws {
        let buffer: FrameBuffer
        var pruningRepository: FrameRepositoryProbe?
        var retainedSpanID: UUID?
        if pruneSharedSpan {
            let now = Date()
            let physicalFrame = StoredFrame(
                id: UUID(), timestamp: now.addingTimeInterval(-120), hash: 215,
                displayID: nil, displayName: nil
            )
            let sessionID = UUID()
            let entries = [physicalFrame.timestamp, now].map { timestamp in
                TimelineEntry(
                    span: TimelineSpan(
                        id: UUID(), frameID: physicalFrame.id, sessionID: sessionID,
                        startedAt: timestamp, observedThroughAt: timestamp,
                        observationCount: 1, displayID: nil, displayName: nil
                    ),
                    frame: physicalFrame
                )
            }
            let repository = FrameRepositoryProbe(
                frames: [physicalFrame], image: try makeStructuredImage(seed: 215),
                exportedURL: directory.appendingPathComponent("unused.jpg"),
                suspendFirstPrune: true, timeline: entries
            )
            pruningRepository = repository
            retainedSpanID = entries[1].span.id
            buffer = try await FrameBuffer(
                retentionPolicy: .default24Hours, storageDirectory: directory,
                diagnosticsLog: nil, frameRepository: repository
            )
        } else {
            buffer = try await makeBuffer()
            await buffer.addFrameSync(try makeStructuredImage(seed: 215), timestamp: Date(), display: nil)
        }
        let frame = try XCTUnwrap(buffer.getFrames().first)
        let cache = buffer.textCache
        await cache.setText("anchor original", for: frame.id)
        await cache.setSearchLayout(SearchTextLayout(lines: [
            SearchTextLine(
                text: "anchor original",
                rect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1),
                words: []
            )
        ]), for: frame.id)
        let layout = SearchTextLayout(lines: [
            SearchTextLine(
                text: "anchor refreshed",
                rect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1),
                words: []
            )
        ])
        let originalHits = try await cache.searchFrameIDs(matching: "anchor")
        XCTAssertEqual(originalHits, [frame.id])

        // Hold the real cache actor in a query so the writer can pass its
        // current-frame check, enqueue a write, and then be cancelled. The
        // main actor stays free; no sleep or new production hook is needed.
        var connection: OpaquePointer?
        let databaseURL = directory.appendingPathComponent("text_cache.sqlite")
        guard sqlite3_open_v2(databaseURL.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let connection else {
            XCTFail("Failed to open synthetic cache")
            return
        }
        sqlite3_busy_timeout(connection, 2_000)
        let seeded = sqlite3_exec(connection, """
            BEGIN IMMEDIATE;
            WITH RECURSIVE frames(n) AS (
                SELECT 1 UNION ALL SELECT n + 1 FROM frames WHERE n < 5000
            )
            INSERT INTO frame_text(frame_id, timestamp, text)
            SELECT printf('10000000-0000-0000-0000-%012d', n), n, 'scan marker' FROM frames;
            INSERT INTO frame_text_fts(frame_id, text)
            SELECT frame_id, text FROM frame_text WHERE frame_id LIKE '10000000-%';
            COMMIT;
            """, nil, nil, nil)
        sqlite3_close(connection)
        XCTAssertEqual(seeded, SQLITE_OK)
        guard seeded == SQLITE_OK else { return }

        let queryEntered = expectation(description: "Query holds cache actor")
        queryEntered.assertForOverFulfill = true
        let releaseQuery = DispatchSemaphore(value: 0)
        defer { releaseQuery.signal() }
        await cache.setQueryProgressHookForTesting {
            queryEntered.fulfill()
            XCTAssertEqual(releaseQuery.wait(timeout: .now() + 5), .success)
            // Abort after the first callback so this gate cannot be entered
            // a second time. The query's handler must clear before the write.
            withUnsafeCurrentTask { $0?.cancel() }
        }
        defer { Task { await cache.setQueryProgressHookForTesting(nil) } }
        let blockedQuery = Task {
            try await cache.searchFrameIDs(matching: "京都")
        }
        await fulfillment(of: [queryEntered], timeout: 2)

        let writerEntered = expectation(description: "Writer reaches cache await")
        let writer = Task { @MainActor in
            writerEntered.fulfill()
            // No suspension before the cache await inside either method.
            if writeLayout {
                return await buffer.cacheSearchLayoutIfCurrent(layout, for: frame)
            }
            return await buffer.cacheOCRTextIfCurrent("anchor refreshed", for: frame)
        }
        await fulfillment(of: [writerEntered], timeout: 2)
        var pendingPrune: Task<Void, Never>?
        if let repository = pruningRepository {
            pendingPrune = Task { @MainActor in
                await buffer.updateRetentionPolicy(
                    RetentionPolicy(tiers: [RetentionTier(maxAge: 60, minimumSpacing: 0)])
                )
            }
            await repository.waitForPruneInvocation()
        } else {
            writer.cancel()
        }
        defer {
            if let repository = pruningRepository {
                Task {
                    await repository.resumeSuspendedPrune()
                    await pendingPrune?.value
                }
            }
        }
        releaseQuery.signal()
        do {
            _ = try await blockedQuery.value
            XCTFail("Expected the gate query to cancel")
        } catch is CancellationError {}
        let published = await writer.value
        await cache.setQueryProgressHookForTesting(nil)

        XCTAssertFalse(published, "A cancelled or pruning-fenced caller must not publish its result")
        XCTAssertTrue(buffer.containsFrame(id: frame.id))
        let hits = try await cache.searchFrameIDs(matching: "anchor")
        let restoredLayout = await cache.getSearchLayout(for: frame.id)
        XCTAssertEqual(hits, [frame.id], "Cancellation or provisional pruning must not delete a current frame's index")
        XCTAssertEqual(restoredLayout?.lines.first?.text, writeLayout ? "anchor refreshed" : "anchor original")
        if !writeLayout {
            let refreshedHits = try await cache.searchFrameIDs(matching: "refreshed")
            XCTAssertEqual(refreshedHits, [frame.id], "The queued write must have committed")
        }
        if let repository = pruningRepository {
            await repository.resumeSuspendedPrune()
            await pendingPrune?.value
            XCTAssertEqual(buffer.getTimelineEntries().map(\.span.id), [try XCTUnwrap(retainedSpanID)])
            let retainedHits = try await cache.searchFrameIDs(matching: "anchor")
            XCTAssertEqual(retainedHits, [frame.id])
        }
    }

    func testSearchLayoutDiagnosticsDistinguishCacheHitAndInvalidationWithoutContent() async throws {
        let diagnostics = InMemoryDiagnosticsLog()
        let buffer = try await makeBuffer(diagnosticsLog: diagnostics)
        await buffer.addFrameSync(try makeStructuredImage(seed: 216), timestamp: Date(), display: nil)
        let frame = try XCTUnwrap(buffer.getFrames().first)
        let privateText = "private-layout-sentinel"
        await buffer.textCache.setSearchLayout(SearchTextLayout(lines: [
            SearchTextLine(text: privateText, rect: .zero, words: [])
        ]), for: frame.id)

        let cached = await buffer.getSearchLayout(for: frame)
        XCTAssertEqual(cached?.lines.first?.text, privateText)
        try await buffer.clear()
        let missing = await buffer.getSearchLayout(for: frame)
        XCTAssertNil(missing)

        let messages = diagnostics.entries.filter { $0.category == "Search" }.map(\.message)
        XCTAssertEqual(messages.count, 2)
        XCTAssertTrue(messages.first?.hasPrefix("Layout outcome=cache_hit total_ms=") == true)
        XCTAssertTrue(messages.last?.hasPrefix("Layout outcome=invalidated total_ms=") == true)
        for message in messages {
            XCTAssertTrue(message.hasSuffix("recognition_ms=0"))
            XCTAssertFalse(message.contains(privateText))
            XCTAssertFalse(message.contains(frame.id.uuidString))
            XCTAssertFalse(message.contains(directory.path))
        }
    }

    func testSuspendedSaveCrossingClearIsPrunedAndRetried() async throws {
        let image = try makeStructuredImage(seed: 9)
        let exactJPEG = Data([0xFF, 0xD8, 0x01, 0xFF, 0xD9])
        let encoderProbe = JPEGEncoderProbe(data: exactJPEG)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            saveOutcome: .durableFrame,
            suspendFirstSave: true
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoderProbe.encode(image: image, quality: quality)
            }
        )
        try await buffer.beginCaptureSession()

        let pendingCapture = Task {
            await buffer.addFrameSync(image, timestamp: Date(), display: nil)
        }
        await repository.waitForSaveInvocation(count: 1)
        let firstSaveRequests = await repository.saveRequests()
        _ = try XCTUnwrap(firstSaveRequests.first?.frame.id)

        try await buffer.clear()
        await repository.resumeSuspendedSave()
        await pendingCapture.value

        let saves = await repository.saveRequests()
        XCTAssertEqual(saves.count, 2)
        XCTAssertNotEqual(saves[0].frame.id, saves[1].frame.id)
        let prunedFrameIDs = await repository.prunedFrameIDs()
        let clearInvocationCount = await repository.clearInvocationCount()
        XCTAssertTrue(prunedFrameIDs.isEmpty)
        XCTAssertEqual(buffer.getFrames().map(\.id), [saves[1].frame.id])
        XCTAssertEqual(clearInvocationCount, 1)
    }

    func testEndingSessionWaitsForAcceptedSaveBeforeClosingRepositorySession() async throws {
        let image = try makeStructuredImage(seed: 91)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            suspendFirstSave: true
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        try await buffer.beginCaptureSession()
        let pendingCapture = Task {
            await buffer.addFrameSync(image, timestamp: Date(), display: nil)
        }
        await repository.waitForSaveInvocation(count: 1)

        let pendingEnd = Task {
            try await buffer.endCaptureSession(reason: .termination)
        }
        await Task.yield()
        let reasonsBeforeSaveCompletes = await repository.recordedEndReasons()
        XCTAssertTrue(reasonsBeforeSaveCompletes.isEmpty)

        await repository.resumeSuspendedSave()
        await pendingCapture.value
        try await pendingEnd.value

        let endReasons = await repository.recordedEndReasons()
        XCTAssertEqual(endReasons, [.termination])
        XCTAssertEqual(buffer.frameCount, 1)
    }

    func testEndThenBeginSerialisesAcrossSuspendedSaveAndCreatesDistinctSession() async throws {
        let image = try makeStructuredImage(seed: 93)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            suspendFirstSave: true
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        let base = Date()
        let firstSession = try await buffer.beginCaptureSession(at: base)
        let pendingCapture = Task {
            await buffer.addFrameSync(image, timestamp: base, display: nil)
        }
        await repository.waitForSaveInvocation(count: 1)

        let pendingEnd = Task {
            try await buffer.endCaptureSession(reason: .sleep)
        }
        await Task.yield()
        let pendingBegin = Task {
            try await buffer.beginCaptureSession(at: base.addingTimeInterval(10))
        }
        await Task.yield()
        let begunBeforeSaveCompletes = await repository.begunSessionIDs()
        XCTAssertEqual(begunBeforeSaveCompletes, [firstSession.id])

        await repository.resumeSuspendedSave()
        await pendingCapture.value
        try await pendingEnd.value
        let secondSession = try await pendingBegin.value

        XCTAssertNotEqual(secondSession.id, firstSession.id)
        let begunSessionIDs = await repository.begunSessionIDs()
        XCTAssertEqual(begunSessionIDs, [firstSession.id, secondSession.id])
        await buffer.addFrameSync(
            try makeStructuredImage(seed: 94),
            timestamp: base.addingTimeInterval(10),
            display: nil
        )
        XCTAssertEqual(buffer.frameCount, 2)
    }

    func testFailedBeginRollsBackCaptureAcceptanceAndCanRetry() async throws {
        let image = try makeStructuredImage(seed: 95)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            beginFailures: 1
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        let base = Date()

        do {
            _ = try await buffer.beginCaptureSession(at: base)
            XCTFail("Expected injected begin failure")
        } catch FrameRepositoryProbeError.beginFailed {
        }
        await buffer.addFrameSync(image, timestamp: base, display: nil)
        let savesAfterFailedBegin = await repository.saveRequests()
        XCTAssertTrue(savesAfterFailedBegin.isEmpty)

        _ = try await buffer.beginCaptureSession(at: base.addingTimeInterval(1))
        await buffer.addFrameSync(
            image,
            timestamp: base.addingTimeInterval(1),
            display: nil
        )
        XCTAssertEqual(buffer.frameCount, 1)
    }

    func testFailedEndIsRetriedBeforeDistinctLaterBegin() async throws {
        let image = try makeStructuredImage(seed: 96)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            endFailures: 1
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        let base = Date()
        let first = try await buffer.beginCaptureSession(at: base)

        do {
            try await buffer.endCaptureSession(reason: .sessionInactive)
            XCTFail("Expected injected end failure")
        } catch FrameRepositoryProbeError.endFailed {
        }
        let second = try await buffer.beginCaptureSession(at: base.addingTimeInterval(10))

        XCTAssertNotEqual(first.id, second.id)
        let recordedEndReasons = await repository.recordedEndReasons()
        XCTAssertEqual(recordedEndReasons, [.sessionInactive, .sessionInactive])
        let begunSessionIDs = await repository.begunSessionIDs()
        XCTAssertEqual(begunSessionIDs, [first.id, second.id])
        await buffer.addFrameSync(
            image,
            timestamp: base.addingTimeInterval(10),
            display: nil
        )
        XCTAssertEqual(buffer.frameCount, 1)
    }

    func testTerminationFlushRetriesPendingCloseWithOriginalReason() async throws {
        let image = try makeStructuredImage(seed: 961)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            endFailures: 1
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        _ = try await buffer.beginCaptureSession()

        do {
            try await buffer.endCaptureSession(reason: .termination)
            XCTFail("Expected injected close failure")
        } catch FrameRepositoryProbeError.endFailed {
        }

        await buffer.flushCaches()

        let reasons = await repository.recordedEndReasons()
        XCTAssertEqual(reasons, [.termination, .termination])
        let sessionIsActive = await repository.captureSessionIsActive()
        XCTAssertFalse(sessionIsActive)
        let flushInvocationCount = await repository.flushInvocationCount()
        XCTAssertEqual(flushInvocationCount, 1, "flushCaches must delegate the repository flush")
    }

    func testClearReopenFailureRecoversOnLaterFrameWithoutManualRestart() async throws {
        let image = try makeStructuredImage(seed: 962)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("unused.jpg")
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        _ = try await buffer.beginCaptureSession()
        await repository.setBeginFailures(1)

        do {
            try await buffer.clear()
            XCTFail("Expected post-clear reopen failure")
        } catch is FrameBufferClearError {
        }
        XCTAssertEqual(buffer.frameCount, 0)

        await buffer.addFrameSync(image, timestamp: Date(), display: nil)

        XCTAssertEqual(buffer.frameCount, 1)
        let saves = await repository.saveRequests()
        XCTAssertEqual(saves.count, 1)
        let begunSessions = await repository.begunSessionIDs()
        XCTAssertEqual(begunSessions.count, 2)
    }

    func testClearRecoveryKeepsOnlyNewestPendingFramePerDisplay() async throws {
        let image = try makeStructuredImage(seed: 963)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("unused.jpg")
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        _ = try await buffer.beginCaptureSession()
        await repository.setBeginFailures(1)
        do {
            try await buffer.clear()
            XCTFail("Expected post-clear reopen failure")
        } catch is FrameBufferClearError {
        }

        let base = Date()
        for offset in 0..<20 {
            buffer.addFrame(
                image,
                timestamp: base.addingTimeInterval(TimeInterval(offset)),
                display: nil
            )
        }
        await repository.waitForSaveInvocation(count: 1)

        let saves = await repository.saveRequests()
        XCTAssertEqual(saves.count, 1)
        XCTAssertEqual(saves.first?.frame.timestamp, base.addingTimeInterval(19))
        try await yieldUntil("the recovered frame to be admitted") { buffer.frameCount >= 1 }
        try await buffer.endCaptureSession(reason: .paused)
    }

    func testClearFencesRecoveryFrameQueuedBeforeTheNewHistoryEpoch() async throws {
        let image = try makeStructuredImage(seed: 964)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            endFailures: 1
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        _ = try await buffer.beginCaptureSession()
        await repository.setBeginFailures(1)
        do {
            try await buffer.clear()
            XCTFail("Expected post-clear reopen failure")
        } catch is FrameBufferClearError {
        }

        await repository.suspendNextBegin()
        buffer.addFrame(image, timestamp: Date(), display: nil)
        await repository.waitForBeginInvocation(count: 3)

        let priorRepositoryGeneration = buffer.repositoryEffectGenerationForTesting
        let replacementClear = Task { @MainActor in
            try await buffer.clear()
        }
        try await yieldUntil("the clear to advance the repository epoch") {
            buffer.repositoryEffectGenerationForTesting != priorRepositoryGeneration
        }
        await repository.resumeSuspendedBegin()
        try await replacementClear.value

        let savesAfterClear = await repository.saveRequests()
        XCTAssertTrue(savesAfterClear.isEmpty)
        XCTAssertEqual(buffer.frameCount, 0)

        let freshTimestamp = Date().addingTimeInterval(1)
        buffer.addFrame(image, timestamp: freshTimestamp, display: nil)
        let saveCompleted = expectation(description: "Fresh capture saved after retrying stale close")
        let savePoll = Task { @MainActor in
            for _ in 0..<100 {
                if await !repository.saveRequests().isEmpty {
                    saveCompleted.fulfill()
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        await fulfillment(of: [saveCompleted], timeout: 2)
        savePoll.cancel()

        let saves = await repository.saveRequests()
        let activeSession = await repository.currentActiveSession()
        XCTAssertEqual(saves.map(\.frame.timestamp), [freshTimestamp])
        XCTAssertNotNil(activeSession)
        try await buffer.endCaptureSession(reason: .paused)
    }

    func testNewerClearDiscardsFailedStaleCloseFromPriorEpoch() async throws {
        let image = try makeStructuredImage(seed: 965)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            endFailures: 1
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        _ = try await buffer.beginCaptureSession()
        await repository.setBeginFailures(1)
        do {
            try await buffer.clear()
            XCTFail("Expected post-clear reopen failure")
        } catch is FrameBufferClearError {
        }

        await repository.suspendNextBegin()
        buffer.addFrame(image, timestamp: Date(), display: nil)
        await repository.waitForBeginInvocation(count: 3)

        let priorRepositoryGeneration = buffer.repositoryEffectGenerationForTesting
        let firstReplacementClear = Task { @MainActor in
            try await buffer.clear()
        }
        try await yieldUntil("the clear to advance the repository epoch") {
            buffer.repositoryEffectGenerationForTesting != priorRepositoryGeneration
        }

        await repository.suspendNextEnd()
        await repository.resumeSuspendedBegin()
        await repository.waitForEndInvocation(count: 1)

        try await buffer.clear()
        await repository.resumeSuspendedEnd()
        try await firstReplacementClear.value

        let freshTimestamp = Date().addingTimeInterval(1)
        buffer.addFrame(image, timestamp: freshTimestamp, display: nil)
        let saveCompleted = expectation(description: "Fresh capture saved after newer clear")
        let savePoll = Task { @MainActor in
            for _ in 0..<100 {
                if await !repository.saveRequests().isEmpty {
                    saveCompleted.fulfill()
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        await fulfillment(of: [saveCompleted], timeout: 2)
        savePoll.cancel()

        let saves = await repository.saveRequests()
        XCTAssertEqual(saves.map(\.frame.timestamp), [freshTimestamp])
        try await buffer.endCaptureSession(reason: .paused)
    }

    func testStopDuringClearPreventsSessionFromReopening() async throws {
        let image = try makeStructuredImage(seed: 92)
        let repository = FrameRepositoryProbe(
            frames: [],
            image: image,
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            suspendClear: true
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        try await buffer.beginCaptureSession()

        let pendingClear = Task {
            try await buffer.clear()
        }
        await repository.waitForClearInvocation()
        let pendingStop = Task {
            try await buffer.endCaptureSession(reason: .sleep)
        }
        await Task.yield()

        await repository.resumeSuspendedClear()
        try await pendingClear.value
        try await pendingStop.value
        await buffer.addFrameSync(image, timestamp: Date(), display: nil)

        XCTAssertEqual(buffer.frameCount, 0)
        let endReasons = await repository.recordedEndReasons()
        XCTAssertTrue(endReasons.isEmpty, "Clear already removed the active session")
        let sessionIsActive = await repository.captureSessionIsActive()
        XCTAssertFalse(sessionIsActive)
    }

    func testRetentionUsesLogicalSpanRecencyAndPrunesOnlyExpiredSpan() async throws {
        let now = Date()
        let recentPhysicalFrame = StoredFrame(
            id: UUID(),
            timestamp: now.addingTimeInterval(-100),
            hash: 11,
            displayID: nil,
            displayName: nil
        )
        let expiredPhysicalFrame = StoredFrame(
            id: UUID(),
            timestamp: now.addingTimeInterval(-50),
            hash: 22,
            displayID: nil,
            displayName: nil
        )
        let sessionID = UUID()
        let recentSpanID = UUID()
        let expiredSpanID = UUID()
        let timeline = [
            TimelineEntry(
                span: TimelineSpan(
                    id: expiredSpanID,
                    frameID: expiredPhysicalFrame.id,
                    sessionID: sessionID,
                    startedAt: expiredPhysicalFrame.timestamp,
                    observedThroughAt: expiredPhysicalFrame.timestamp,
                    observationCount: 1,
                    displayID: nil,
                    displayName: nil
                ),
                frame: expiredPhysicalFrame
            ),
            TimelineEntry(
                span: TimelineSpan(
                    id: recentSpanID,
                    frameID: recentPhysicalFrame.id,
                    sessionID: sessionID,
                    startedAt: recentPhysicalFrame.timestamp,
                    observedThroughAt: now,
                    observationCount: 7,
                    displayID: nil,
                    displayName: nil
                ),
                frame: recentPhysicalFrame
            )
        ]
        let repository = FrameRepositoryProbe(
            frames: [recentPhysicalFrame, expiredPhysicalFrame],
            image: try makeStructuredImage(seed: 101),
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            timeline: timeline
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )

        await buffer.updateRetentionPolicy(
            RetentionPolicy(tiers: [RetentionTier(maxAge: 10, minimumSpacing: 0)])
        )

        XCTAssertEqual(buffer.getTimelineEntries().map(\.span.id), [recentSpanID])
        XCTAssertEqual(buffer.getFrames().map(\.id), [recentPhysicalFrame.id])
        XCTAssertEqual(buffer.getFrames().map(\.timestamp), [now])
        let prunedSpanIDs = await repository.prunedFrameIDs()
        XCTAssertEqual(prunedSpanIDs, [expiredSpanID])
    }

    func testPruningFinalSpanExplicitlyDeletesOCRAndLayoutFromEmptyHistory() async throws {
        let frame = StoredFrame(
            id: UUID(),
            timestamp: Date().addingTimeInterval(-120),
            hash: 31,
            displayID: nil,
            displayName: nil
        )
        let repository = FrameRepositoryProbe(
            frames: [frame],
            image: try makeStructuredImage(seed: 102),
            exportedURL: directory.appendingPathComponent("unused.jpg")
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        await buffer.textCache.setText("final physical frame", for: frame.id, timestamp: frame.timestamp)
        await buffer.textCache.setSearchLayout(
            SearchTextLayout(lines: []),
            for: frame.id,
            timestamp: frame.timestamp
        )

        await buffer.updateRetentionPolicy(
            RetentionPolicy(tiers: [RetentionTier(maxAge: 1, minimumSpacing: 0)])
        )

        XCTAssertTrue(buffer.getTimelineEntries().isEmpty)
        let hasText = await buffer.textCache.hasCachedText(for: frame.id)
        let layout = await buffer.textCache.getSearchLayout(for: frame.id)
        XCTAssertFalse(hasText)
        XCTAssertNil(layout)
    }

    func testPruneFenceRejectsOCRWhilePhysicalFrameRemovalIsInFlight() async throws {
        let frame = StoredFrame(
            id: UUID(),
            timestamp: Date().addingTimeInterval(-120),
            hash: 32,
            displayID: nil,
            displayName: nil
        )
        let repository = FrameRepositoryProbe(
            frames: [frame],
            image: try makeStructuredImage(seed: 103),
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            suspendFirstPrune: true
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )
        let projectedFrame = try XCTUnwrap(buffer.getFrames().first)

        let pendingPrune = Task { @MainActor in
            await buffer.updateRetentionPolicy(
                RetentionPolicy(tiers: [RetentionTier(maxAge: 1, minimumSpacing: 0)])
            )
        }
        await repository.waitForPruneInvocation()

        let cached = await buffer.cacheOCRTextIfCurrent("must not survive", for: projectedFrame)
        XCTAssertFalse(cached)
        await repository.resumeSuspendedPrune()
        await pendingPrune.value

        let hasText = await buffer.textCache.hasCachedText(for: frame.id)
        XCTAssertFalse(hasText)
    }

    /// Regression: uniform solid-colour frames used to hash to 0, which the
    /// dedupe path treats as the "no hash" legacy sentinel, so every capture
    /// of a static solid screen was stored. They must dedupe like any other
    /// identical frame within the minimum spacing window.
    func testIdenticalUniformFramesWithinSpacingAreDeduplicated() async throws {
        let encoderProbe = JPEGEncoderProbe(data: Data([0xFF, 0xD8, 0x28, 0xFF, 0xD9]))
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            historyStorageMode: .allDisk,
            jpegEncoder: FrameJPEGEncoder { image, quality in
                encoderProbe.encode(image: image, quality: quality)
            }
        )
        try await buffer.beginCaptureSession(at: Date(timeIntervalSince1970: 0))
        let uniform = try XCTUnwrap(TestImageFactory.makeSolidImage(width: 32, height: 32, level: 40))
        let base = Date()

        await buffer.addFrameSync(uniform, timestamp: base, display: nil)
        await buffer.addFrameSync(uniform, timestamp: base.addingTimeInterval(0.1), display: nil)

        XCTAssertEqual(buffer.frameCount, 1)
        XCTAssertEqual(
            encoderProbe.observation().invocationCount, 1,
            "Span persistence must not increase pHash cadence"
        )
    }

    /// Identical frames beyond the minimum spacing extend one durable span.
    func testIdenticalFramesBeyondSpacingExtendOneDurableSpan() async throws {
        let buffer = try await makeBuffer()
        let uniform = try XCTUnwrap(TestImageFactory.makeSolidImage(width: 32, height: 32, level: 40))
        let base = Date()

        await buffer.addFrameSync(uniform, timestamp: base, display: nil)
        await buffer.addFrameSync(uniform, timestamp: base.addingTimeInterval(1), display: nil)
        await buffer.flushCaches()

        XCTAssertEqual(buffer.frameCount, 1)
        let statistics = await buffer.storageStatistics()
        XCTAssertEqual(statistics.frameCount, 1)
        XCTAssertEqual(statistics.timelineSpanCount, 1)
        XCTAssertEqual(statistics.observationCount, 2)
    }

    func testVisuallyDistinctFramesWithinSpacingAreBothStored() async throws {
        let buffer = try await makeBuffer()
        let base = Date()

        await buffer.addFrameSync(try makeStructuredImage(seed: 1), timestamp: base, display: nil)
        await buffer.addFrameSync(
            try makeStructuredImage(seed: 2),
            timestamp: base.addingTimeInterval(0.1),
            display: nil
        )

        XCTAssertEqual(buffer.frameCount, 2)
    }

    func testDedupeIsScopedPerDisplay() async throws {
        let buffer = try await makeBuffer()
        let uniform = try XCTUnwrap(TestImageFactory.makeSolidImage(width: 32, height: 32, level: 40))
        let base = Date()
        let displayA = DisplayInfo(id: UUID(), displayID: 1, name: "A")
        let displayB = DisplayInfo(id: UUID(), displayID: 2, name: "B")

        await buffer.addFrameSync(uniform, timestamp: base, display: displayA)
        await buffer.addFrameSync(uniform, timestamp: base.addingTimeInterval(0.1), display: displayB)

        // The same pixels arriving on a different display are not duplicates.
        XCTAssertEqual(buffer.frameCount, 2)
    }

    func testFilteredTimelineFiltersByDisplayAndIncludesLegacyOnRequest() async throws {
        let buffer = try await makeBuffer()
        let base = Date().addingTimeInterval(-10)
        let displayA = DisplayInfo(id: UUID(), displayID: 1, name: "A")
        let displayB = DisplayInfo(id: UUID(), displayID: 2, name: "B")

        await buffer.addFrameSync(try makeStructuredImage(seed: 1), timestamp: base, display: displayA)
        await buffer.addFrameSync(
            try makeStructuredImage(seed: 2),
            timestamp: base.addingTimeInterval(1),
            display: displayB
        )
        await buffer.addFrameSync(
            try makeStructuredImage(seed: 3),
            timestamp: base.addingTimeInterval(2),
            display: nil
        )

        let entries = buffer.getTimelineEntries()
        let displayAOnly = buffer.filteredTimelineEntries(from: entries, displayID: displayA.id)
        XCTAssertEqual(displayAOnly.map(\.span.displayID), [displayA.id])

        let displayAWithLegacy = buffer.filteredTimelineEntries(
            from: entries,
            displayID: displayA.id,
            includeLegacyFrames: true
        )
        XCTAssertEqual(displayAWithLegacy.count, 2)
        XCTAssertEqual(displayAWithLegacy.compactMap(\.span.displayID), [displayA.id])
    }

    func testFilteredTimelineUsesObservedThroughForAgeAndPreservesSpanIdentity() async throws {
        let now = Date()
        let physical = StoredFrame(
            id: UUID(),
            timestamp: now.addingTimeInterval(-3_600),
            hash: 0xAA,
            displayID: nil,
            displayName: nil
        )
        let recentSpan = TimelineEntry(
            span: TimelineSpan(
                id: UUID(),
                frameID: physical.id,
                sessionID: UUID(),
                startedAt: now.addingTimeInterval(-3_600),
                observedThroughAt: now.addingTimeInterval(-10),
                observationCount: 4,
                displayID: nil,
                displayName: nil
            ),
            frame: physical
        )
        let repository = FrameRepositoryProbe(
            frames: [physical],
            image: try makeStructuredImage(seed: 180),
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            timeline: [recentSpan]
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )

        let entries = buffer.filteredTimelineEntries(
            from: buffer.getTimelineEntries(),
            recentWindow: 30,
            maximumAge: 60,
            now: now
        )

        XCTAssertEqual(entries.map(\.span.id), [recentSpan.span.id])
        XCTAssertEqual(entries.only?.frame.id, physical.id)
        XCTAssertEqual(buffer.getFrames().only?.timestamp, recentSpan.span.observedThroughAt)
    }

    func testFilteredTimelineKeepsRecentCadenceAndCollapsesOlderNearDuplicates() async throws {
        let now = Date()
        let sessionID = UUID()
        func entry(offset: TimeInterval) -> TimelineEntry {
            let frame = StoredFrame(
                id: UUID(),
                timestamp: now.addingTimeInterval(offset),
                hash: 0xF0,
                displayID: nil,
                displayName: nil
            )
            return TimelineEntry(
                span: TimelineSpan(
                    id: UUID(),
                    frameID: frame.id,
                    sessionID: sessionID,
                    startedAt: frame.timestamp,
                    observedThroughAt: frame.timestamp,
                    observationCount: 1,
                    displayID: nil,
                    displayName: nil
                ),
                frame: frame
            )
        }
        let entries = [entry(offset: -1_000), entry(offset: -900), entry(offset: -20), entry(offset: -10)]
        let repository = FrameRepositoryProbe(
            frames: entries.map(\.frame),
            image: try makeStructuredImage(seed: 182),
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            timeline: entries
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )

        XCTAssertEqual(
            buffer.filteredTimelineEntries(from: buffer.getTimelineEntries(), recentWindow: 60, now: now).map(\.span.id),
            [entries[0].span.id, entries[2].span.id, entries[3].span.id]
        )
    }

    func testUnscopedTimelineDedupeKeepsIndependentPerDisplayBaselines() async throws {
        let now = Date()
        let displayA = UUID()
        let displayB = UUID()
        let sessionID = UUID()
        func entry(offset: TimeInterval, displayID: UUID?) -> TimelineEntry {
            let frame = StoredFrame(
                id: UUID(),
                timestamp: now.addingTimeInterval(offset),
                hash: 0xF0,
                displayID: displayID,
                displayName: nil
            )
            return TimelineEntry(
                span: TimelineSpan(
                    id: UUID(),
                    frameID: frame.id,
                    sessionID: sessionID,
                    startedAt: frame.timestamp,
                    observedThroughAt: frame.timestamp,
                    observationCount: 1,
                    displayID: displayID,
                    displayName: nil
                ),
                frame: frame
            )
        }
        let firstA = entry(offset: -1_000, displayID: displayA)
        let firstB = entry(offset: -900, displayID: displayB)
        let firstLegacy = entry(offset: -850, displayID: nil)
        let secondA = entry(offset: -800, displayID: displayA)
        let secondLegacy = entry(offset: -750, displayID: nil)
        let entries = [firstA, firstB, firstLegacy, secondA, secondLegacy]
        let repository = FrameRepositoryProbe(
            frames: entries.map(\.frame),
            image: try makeStructuredImage(seed: 184),
            exportedURL: directory.appendingPathComponent("unused.jpg"),
            timeline: entries
        )
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository
        )

        XCTAssertEqual(
            buffer.filteredTimelineEntries(from: buffer.getTimelineEntries(), recentWindow: 60, now: now).map(\.span.id),
            [firstA.span.id, firstB.span.id, firstLegacy.span.id]
        )
    }

    func testAllDiskMissingActivePayloadReplacementReconcilesProjectionAndOCR() async throws {
        try await assertMissingActivePayloadReconciliation(failReplacement: false)
    }

    func testAllDiskMissingActivePayloadFailedReplacementReconcilesCommittedDeletion() async throws {
        try await assertMissingActivePayloadReconciliation(failReplacement: true)
    }

    // Also witnesses HybridFrameRepository invalidating a missing durable-only
    // active payload before a fresh capture (see Docs/testing-policy.md).
    func testHybridMissingActivePayloadFailedReplacementReconcilesCommittedDeletion() async throws {
        try await assertMissingActivePayloadReconciliation(failReplacement: true, hybrid: true)
    }

    // Also witnesses HybridFrameRepository invalidating a missing durable-only
    // active payload before a fresh capture (see Docs/testing-policy.md).
    func testHybridMissingActivePayloadReplacementReconcilesProjectionAndOCR() async throws {
        try await assertMissingActivePayloadReconciliation(failReplacement: false, hybrid: true)
    }

    private func assertMissingActivePayloadReconciliation(failReplacement: Bool, hybrid: Bool = false) async throws {
        let image = try makeStructuredImage(seed: 113)
        let jpeg = try XCTUnwrap(ImageEncoder.jpegData(from: image, quality: 0.8))
        let encoder = JPEGEncoderProbe(data: jpeg)
        let store = try FrameStore(directory: directory)
        let repository: any FrameRepository
        if hybrid {
            // Force durable-only residency without evicting any live user's data.
            repository = HybridFrameRepository(frameStore: store, byteCap: 1)
        } else {
            repository = DiskFrameRepository(frameStore: store)
        }
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            frameRepository: repository,
            historyStorageMode: hybrid ? .hybridRAM(byteCap: 1) : .allDisk,
            jpegEncoder: FrameJPEGEncoder { source, quality in
                encoder.encode(image: source, quality: quality)
            }
        )
        let base = Date()
        try await buffer.beginCaptureSession(at: base)
        await buffer.addFrameSync(image, timestamp: base, display: nil)
        let oldEntry = try XCTUnwrap(buffer.getTimelineEntries().only)
        let cached = await buffer.cacheOCRTextIfCurrent("phantom synthetic OCR", for: oldEntry.frame)
        XCTAssertTrue(cached)
        _ = try await buffer.getPreviewImage(for: oldEntry.frame, fittingPixelSize: previewBounds)
        let metadata = await store.getAllMetadata()
        let oldMetadata = try XCTUnwrap(metadata.only)
        XCTAssertEqual(oldMetadata.id, oldEntry.frame.id)
        let payloadURL = directory.appendingPathComponent("frames", isDirectory: true)
            .appendingPathComponent(oldMetadata.filename)
        try FileManager.default.removeItem(at: payloadURL)

        if failReplacement {
            // The existing durableCommitHook only covers promotion/checkpoint,
            // not insertCapture. Fail only the replacement INSERT; the earlier
            // broken-span prune must remain committed and readable.
            try executeSQLite(
                databaseURL: directory.appendingPathComponent("frames.sqlite"),
                sql: """
                    CREATE TRIGGER fail_s4_replacement BEFORE INSERT ON frames
                    BEGIN SELECT RAISE(ABORT, 'injected replacement failure'); END;
                    """
            )
        }

        // Equal images have equal pHashes, so explicitly cross the all-disk
        // duplicate cadence rather than relying on admission by hash distance.
        let replacementTimestamp = base.addingTimeInterval(
            DuplicateFramePolicy.standard.minimumSpacing + 1
        )
        await buffer.addFrameSync(image, timestamp: replacementTimestamp, display: nil)
        XCTAssertEqual(encoder.observation().invocationCount, 2, "Both captures must reach encoding")

        let canonicalEntries = await store.getTimelineEntries()
        let canonicalMetadata = await store.getAllMetadata()
        XCTAssertEqual(canonicalEntries.count, failReplacement ? 0 : 1)
        XCTAssertEqual(Set(canonicalMetadata.map(\.id)), Set(canonicalEntries.map(\.frame.id)))
        XCTAssertFalse(canonicalEntries.contains { $0.span.id == oldEntry.span.id })
        XCTAssertFalse(canonicalMetadata.contains { $0.id == oldEntry.frame.id })
        XCTAssertEqual(
            Set(buffer.getTimelineEntries().map(\.span.id)),
            Set(canonicalEntries.map(\.span.id))
        )
        XCTAssertEqual(Set(buffer.getFrames().map(\.id)), Set(canonicalMetadata.map(\.id)))
        XCTAssertFalse(buffer.containsFrame(id: oldEntry.frame.id))
        let oldTextCached = await buffer.textCache.hasCachedText(for: oldEntry.frame.id)
        XCTAssertFalse(oldTextCached, "Committed payload removal must evict the OCR row")
        let oldMatches = try await buffer.textCache.searchFrameIDs(matching: "phantom")
        XCTAssertTrue(oldMatches.isEmpty)
        let staleWriteAccepted = await buffer.cacheOCRTextIfCurrent("phantom stale write", for: oldEntry.frame)
        XCTAssertFalse(staleWriteAccepted)
        do {
            _ = try await buffer.getPreviewImage(for: oldEntry.frame, fittingPixelSize: previewBounds)
            XCTFail("Deleted identity must not remain readable from the decoded-image cache")
        } catch {
            // The unlinked payload cannot be loaded once its cached image is evicted.
        }

        if !failReplacement {
            let replacement = try XCTUnwrap(canonicalEntries.only)
            XCTAssertNotEqual(replacement.frame.id, oldEntry.frame.id)
            let replacementCached = await buffer.cacheOCRTextIfCurrent(
                "replacement synthetic OCR", for: replacement.frame
            )
            XCTAssertTrue(replacementCached)
            let replacementMatches = try await buffer.textCache.searchFrameIDs(
                matching: "replacement"
            )
            XCTAssertEqual(replacementMatches, [replacement.frame.id])
        }
    }

    func testReopenPreservesLogicalRecencyDisplaysAndSearchTimestampForExtendedSpan() async throws {
        let base = Date()
        let displayA = DisplayInfo(id: UUID(), displayID: 1, name: "A")
        let displayB = DisplayInfo(id: UUID(), displayID: 2, name: "B")
        let imageA = try makeStructuredImage(seed: 111)
        let imageB = try makeStructuredImage(seed: 112)
        let frameAID: UUID

        do {
            let buffer = try await FrameBuffer(
                retentionPolicy: .default24Hours,
                storageDirectory: directory,
                diagnosticsLog: nil,
                historyStorageMode: .allDisk
            )
            try await buffer.beginCaptureSession(at: base.addingTimeInterval(-1))
            await buffer.addFrameSync(imageA, timestamp: base, display: displayA)
            let frameA = try XCTUnwrap(buffer.getFrames().first)
            frameAID = frameA.id
            _ = await buffer.cacheOCRTextIfCurrent("logical recency survives reopen", for: frameA)
            await buffer.addFrameSync(
                imageB,
                timestamp: base.addingTimeInterval(1),
                display: displayB
            )
            await buffer.addFrameSync(
                imageA,
                timestamp: base.addingTimeInterval(2),
                display: displayA
            )
            try await buffer.endCaptureSession(reason: .termination)
            await buffer.flushCaches()
        }

        let reopened = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            historyStorageMode: .allDisk
        )
        let frames = reopened.getFrames()
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames.last?.id, frameAID)
        XCTAssertEqual(
            try XCTUnwrap(frames.last?.timestamp).timeIntervalSince1970,
            base.addingTimeInterval(2).timeIntervalSince1970,
            accuracy: 0.000_001
        )
        XCTAssertEqual(reopened.knownDisplays().map(\.name), ["A", "B"])
        let matches = try await reopened.textCache.searchFrameIDs(
            matching: "logical recency",
            since: base.addingTimeInterval(1.5)
        )
        XCTAssertEqual(matches, [frameAID])
        let cachedCount = await reopened.textCache.count
        XCTAssertEqual(cachedCount, 1)
    }

    func testEqualTimestampLiveOrderMatchesReopenedDurableOrder() async throws {
        let base = Date()
        let displayA = DisplayInfo(id: UUID(), displayID: 1, name: "A")
        let displayB = DisplayInfo(id: UUID(), displayID: 2, name: "B")
        let liveTimelineIDs: [UUID]
        let liveFrameIDs: [UUID]
        do {
            let buffer = try await FrameBuffer(
                retentionPolicy: .default24Hours,
                storageDirectory: directory,
                diagnosticsLog: nil,
                historyStorageMode: .allDisk
            )
            try await buffer.beginCaptureSession(at: base.addingTimeInterval(-1))
            await buffer.addFrameSync(
                try makeStructuredImage(seed: 201),
                timestamp: base,
                display: displayA
            )
            await buffer.addFrameSync(
                try makeStructuredImage(seed: 202),
                timestamp: base,
                display: displayB
            )
            liveTimelineIDs = buffer.getTimelineEntries().map(\.span.id)
            liveFrameIDs = buffer.getFrames().map(\.id)
            try await buffer.endCaptureSession(reason: .termination)
            await buffer.flushCaches()
        }

        let reopened = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            historyStorageMode: .allDisk
        )

        XCTAssertEqual(reopened.getTimelineEntries().map(\.span.id), liveTimelineIDs)
        XCTAssertEqual(reopened.getFrames().map(\.id), liveFrameIDs)
    }

    func testReopenWithForeignFramesDirectoryLoadsNoPhantomFrames() async throws {
        do {
            let buffer = try await makeBuffer()
            await buffer.addFrameSync(try makeStructuredImage(seed: 1), timestamp: Date(), display: nil)
            XCTAssertEqual(buffer.frameCount, 1)
            try await buffer.endCaptureSession(reason: .termination)
            await buffer.flushCaches()
        }
        // A frames directory owned by another store is moved to recovery
        // whole, leaving this store's rows without payloads.
        try Data("another-store\n".utf8).write(to: FrameStore.ownedStoreMarkerURL(in: directory))

        let reopened = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            historyStorageMode: .allDisk
        )

        XCTAssertEqual(reopened.frameCount, 0)
        XCTAssertTrue(reopened.getTimelineEntries().isEmpty)
    }

    func testClearEmptiesBufferAndDiskAndStaysUsable() async throws {
        let buffer = try await makeBuffer()
        let base = Date()
        await buffer.addFrameSync(try makeStructuredImage(seed: 1), timestamp: base, display: nil)
        await buffer.addFrameSync(
            try makeStructuredImage(seed: 2),
            timestamp: base.addingTimeInterval(1),
            display: nil
        )

        try await buffer.clear()

        XCTAssertEqual(buffer.frameCount, 0)
        let framesDirectory = directory.appendingPathComponent("frames", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: framesDirectory.path)
        XCTAssertEqual(files, [".store-id"])

        // The buffer must accept new captures after a clear.
        await buffer.addFrameSync(
            try makeStructuredImage(seed: 3),
            timestamp: base.addingTimeInterval(2),
            display: nil
        )
        XCTAssertEqual(buffer.frameCount, 1)
    }

    /// A reader that outlasts the clear leaves its disk cleanup pending; see
    /// `TextCacheTests` and `FrameStoreTests`. Quit must finish it.
    func testQuitFlushFinishesTheCleanupAClearCouldNotFinish() async throws {
        let marker = "zqxheldmarker2718"
        let databaseURL = directory.appendingPathComponent("text_cache.sqlite")
        let buffer = try await makeBuffer()
        await buffer.textCache.setText("\(marker) text", for: UUID())
        let reader = try HeldSQLiteReader(databaseURL: databaseURL, sql: "SELECT text FROM frame_text;")

        // The history is gone, so the clear succeeds.
        try await buffer.clear()
        reader.release()
        XCTAssertFalse(SQLiteStoreFiles.filesContaining(marker, databaseURL: databaseURL).isEmpty)

        await buffer.flushCaches()

        XCTAssertEqual(SQLiteStoreFiles.filesContaining(marker, databaseURL: databaseURL), [])
        XCTAssertNil(try SQLiteStoreFiles.text("SELECT step FROM pending_cleanup;", databaseURL: databaseURL))
    }

    /// While the app keeps running, the next capture's maintenance retries it.
    func testNextCaptureRetriesTheCleanupAClearCouldNotFinish() async throws {
        let pendingStep = "SELECT value FROM store_meta WHERE key = 'pending_cleanup';"
        let databaseURL = directory.appendingPathComponent("frames.sqlite")
        let buffer = try await FrameBuffer(
            retentionPolicy: .default24Hours,
            storageDirectory: directory,
            diagnosticsLog: nil,
            historyStorageMode: .hybridRAM(byteCap: HistoryStorageMode.defaultHybridByteCap)
        )
        try await buffer.beginCaptureSession(at: Date(timeIntervalSince1970: 0))
        let reader = try HeldSQLiteReader(databaseURL: databaseURL, sql: "SELECT value FROM store_meta;")

        try await buffer.clear()
        reader.release()
        XCTAssertEqual(try SQLiteStoreFiles.text(pendingStep, databaseURL: databaseURL), "truncate")

        await buffer.addFrameSync(try makeStructuredImage(seed: 1), timestamp: Date(), display: nil)

        XCTAssertEqual(buffer.frameCount, 1)
        XCTAssertNil(try SQLiteStoreFiles.text(pendingStep, databaseURL: databaseURL))
    }

    /// A capture timestamped before the fresh post-clear session must neither
    /// deadlock nor leak back into cleared history.
    func testClearDuringPendingSyncIngestDoesNotCrossTheNewSessionBoundary() async throws {
        let buffer = try await makeBuffer()
        let image = try makeStructuredImage(seed: 1)

        let pendingCapture = Task {
            await buffer.addFrameSync(image, timestamp: Date(), display: nil)
        }
        try await buffer.clear()
        await pendingCapture.value

        XCTAssertEqual(buffer.frameCount, 0)
    }

    /// Firing far more async captures than the ingest backlog allows must
    /// keep the buffer internally consistent (ordered, lookup in sync) while
    /// older backlog entries are shed.
    func testAsyncIngestBacklogSheddingKeepsBufferConsistent() async throws {
        let buffer = try await makeBuffer()
        let base = Date().addingTimeInterval(-60)

        for index in 0..<20 {
            buffer.addFrame(
                try makeStructuredImage(seed: index),
                timestamp: base.addingTimeInterval(Double(index)),
                display: nil
            )
        }
        await buffer.flushCaches()

        let frames = buffer.getFrames()
        for frame in frames {
            XCTAssertTrue(buffer.containsFrame(id: frame.id))
        }
        // The 20 captures queue before ingest runs, so the six-entry backlog
        // keeps only the newest six, in chronological order.
        XCTAssertEqual(
            frames.map(\.timestamp),
            (14..<20).map { base.addingTimeInterval(Double($0)) }
        )
    }

    func testSyncIngestPriorityDiscardsQueuedAsyncBacklog() async throws {
        let buffer = try await makeBuffer()
        let image = try makeStructuredImage(seed: 1)
        let base = Date()

        for index in 0..<6 {
            buffer.addFrame(image, timestamp: base.addingTimeInterval(TimeInterval(index)), display: nil)
        }
        await buffer.addFrameSync(image, timestamp: base.addingTimeInterval(10), display: nil)
        await buffer.flushCaches()

        // Had the queued async captures run, the span would start at `base`
        // and the sync capture would only extend it.
        let entries = buffer.getTimelineEntries()
        XCTAssertEqual(entries.map(\.span.startedAt), [base.addingTimeInterval(10)])
        XCTAssertEqual(entries.map(\.span.observationCount), [1])
    }

    /// A corrupt frame database starts the buffer empty; the init-time text-cache
    /// prune must not treat that empty frame set as licence to wipe the whole
    /// OCR index.
    func testCorruptFrameDatabaseDoesNotWipeTextCacheOnInit() async throws {
        let frameID: UUID
        do {
            let buffer = try await makeBuffer()
            await buffer.addFrameSync(try makeStructuredImage(seed: 1), timestamp: Date(), display: nil)
            let frame = try XCTUnwrap(buffer.getFrames().first)
            frameID = frame.id
            _ = await buffer.cacheOCRTextIfCurrent("hello world", for: frame)
            await buffer.flushCaches()
        }

        try Data("not a sqlite database".utf8).write(
            to: directory.appendingPathComponent("frames.sqlite"),
            options: .atomic
        )

        let reopened = try await makeBuffer()

        XCTAssertEqual(reopened.frameCount, 0)
        let cachedCount = await reopened.textCache.count
        XCTAssertEqual(cachedCount, 1)
        let hasText = await reopened.textCache.hasCachedText(for: frameID)
        XCTAssertTrue(hasText)
    }

    func testVersionOneMigrationPreservesFrameIdentityAndItsOCRCache() async throws {
        let frame: FrameMetadata
        do {
            let store = try FrameStore(directory: directory)
            _ = try await store.beginCaptureSession(at: Date(timeIntervalSince1970: 7_100))
            frame = try await store.recordTestCapture(
                makeStructuredImage(seed: 71),
                timestamp: Date(timeIntervalSince1970: 7_100),
                hash: 71,
                displayID: nil,
                displayName: nil
            )
            await store.flush()
        }
        do {
            let textCache = TextCache(directory: directory)
            await textCache.setText("preserved legacy OCR", for: frame.id, timestamp: frame.timestamp)
        }
        try executeSQLite(
            databaseURL: directory.appendingPathComponent("frames.sqlite"),
            sql:
                """
                PRAGMA foreign_keys=OFF;
                DROP TABLE frame_spans;
                DROP TABLE capture_sessions;
                PRAGMA user_version=1;
                """
        )

        let reopened = try await makeBuffer()

        XCTAssertEqual(reopened.getFrames().map(\.id), [frame.id])
        let hasCachedText = await reopened.textCache.hasCachedText(for: frame.id)
        let searchMatches = try await reopened.textCache.searchFrameIDs(
            matching: "preserved legacy"
        )
        XCTAssertTrue(hasCachedText)
        XCTAssertEqual(searchMatches, [frame.id])
    }

    func testStartupDoesNotMaterialiseFrameWhoseFullImageIsMissing() async throws {
        let frameID: UUID
        do {
            let buffer = try await makeBuffer()
            await buffer.addFrameSync(try makeStructuredImage(seed: 1), timestamp: Date(), display: nil)
            frameID = try XCTUnwrap(buffer.getFrames().first?.id)
            await buffer.flushCaches()
        }

        let missingImageURL = directory
            .appendingPathComponent("frames", isDirectory: true)
            .appendingPathComponent("\(frameID.uuidString).jpg")
        try FileManager.default.removeItem(at: missingImageURL)

        let reopened = try await makeBuffer()

        XCTAssertEqual(reopened.frameCount, 0)
        XCTAssertFalse(reopened.containsFrame(id: frameID))
    }

    /// Deterministic pattern per seed with strong structural differences so
    /// perceptual hashes are far apart between seeds.
    private func makeTimelineEntry(at timestamp: Date, hash: UInt64) -> TimelineEntry {
        let frame = StoredFrame(
            id: UUID(),
            timestamp: timestamp,
            hash: hash,
            displayID: nil,
            displayName: nil
        )
        return TimelineEntry(
            span: TimelineSpan(
                id: UUID(),
                frameID: frame.id,
                sessionID: UUID(),
                startedAt: timestamp,
                observedThroughAt: timestamp,
                observationCount: 1,
                displayID: nil,
                displayName: nil
            ),
            frame: frame
        )
    }

    /// Captures append or extend the newest span in place and fall back to a
    /// full re-sort otherwise. Random captures across three displays (one
    /// without an ID), cross-display timestamps out of order, repeated images,
    /// RAM eviction, pause/resume, and prunes must always leave the projection
    /// a full rebuild would, over the entries the repository holds.
    func testRandomCapturesKeepTimelineEqualToFullRebuild() async throws {
        let images = try (0..<4).map { try makeStructuredImage(seed: 300 + $0) }
        let displays: [DisplayInfo?] = [
            DisplayInfo(id: UUID(), displayID: 1, name: "A"),
            DisplayInfo(id: UUID(), displayID: 2, name: "B"),
            nil
        ]
        for (modeIndex, byteCap) in [nil, 4_000].enumerated() {
            for seed in 0..<3 {
                let storage = directory.appendingPathComponent("random-\(modeIndex)-\(seed)", isDirectory: true)
                let store = try FrameStore(directory: storage)
                let repository: any FrameRepository = byteCap.map {
                    HybridFrameRepository(frameStore: store, byteCap: $0)
                } ?? DiskFrameRepository(frameStore: store)
                let buffer = try await FrameBuffer(
                    retentionPolicy: .default24Hours,
                    storageDirectory: storage,
                    diagnosticsLog: nil,
                    frameRepository: repository,
                    historyStorageMode: byteCap.map { .hybridRAM(byteCap: $0) } ?? .allDisk
                )
                var generator = SeededGenerator(seed: UInt64(seed + 1) &* 0x9E37_79B9_7F4A_7C15)
                var clock = Date().addingTimeInterval(-3_600)
                try await buffer.beginCaptureSession(at: clock)
                let context = "mode \(modeIndex) seed \(seed)"

                for step in 0..<150 {
                    let roll = Int.random(in: 0..<100, using: &generator)
                    if roll < 4 {
                        try await buffer.endCaptureSession(reason: .paused)
                        clock.addTimeInterval(5)
                        try await buffer.beginCaptureSession(at: clock)
                    } else if roll < 7 {
                        let oldest = buffer.getTimelineEntries().map(\.span.observedThroughAt).min() ?? clock
                        let age = Date().timeIntervalSince(oldest) - Double.random(in: 0...60, using: &generator)
                        await buffer.updateRetentionPolicy(
                            RetentionPolicy(tiers: [RetentionTier(maxAge: max(1, age), minimumSpacing: 0)])
                        )
                    } else {
                        // Mostly forward; sometimes another display reports a
                        // slightly earlier time than the newest span, or the
                        // same time, which ties the observation baselines.
                        let advance = roll < 15 ? -0.3 : roll < 25 ? 0 : Double.random(in: 0.2...4, using: &generator)
                        clock.addTimeInterval(advance)
                        let repeatsImage = Int.random(in: 0..<100, using: &generator) < 55
                        let image = images[repeatsImage ? 0 : Int.random(in: 0..<images.count, using: &generator)]
                        let display = displays[Int.random(in: 0..<displays.count, using: &generator)]
                        await buffer.addFrameSync(image, timestamp: clock, display: display)
                    }
                    XCTAssertTrue(
                        buffer.timelineProjectionMatchesFullRebuildForTesting(),
                        "\(context) step \(step)"
                    )
                    if step % 25 == 24 {
                        let repositoryTimeline = await repository.orderedTimeline()
                        XCTAssertEqual(
                            timelineDifferences(buffer.getTimelineEntries(), repositoryTimeline),
                            [],
                            "\(context) step \(step)"
                        )
                    }
                }
                XCTAssertGreaterThan(buffer.getTimelineEntries().count, 5, context)
                try await buffer.endCaptureSession(reason: .paused)
            }
        }
    }

    /// Each step reaches one condition that alone keeps a save out of the
    /// in-place path: real repositories rarely produce these upserts, so the
    /// probe scripts them. Order, browsing order, and the duplicate baseline
    /// must still match a full rebuild.
    func testOutOfPlaceUpsertsStillMatchFullRebuild() async throws {
        let a = UUID()
        let b = UUID()
        func entry(
            _ id: UUID, start: Double, through: Double, display: UUID, hash: UInt64 = 1, frame frameID: UUID? = nil
        ) -> TimelineEntry {
            let frame = StoredFrame(
                id: frameID ?? id, timestamp: Date(timeIntervalSince1970: start), hash: hash,
                displayID: display, displayName: nil
            )
            return TimelineEntry(
                span: TimelineSpan(
                    id: id, frameID: frame.id, sessionID: UUID(),
                    startedAt: Date(timeIntervalSince1970: start),
                    observedThroughAt: Date(timeIntervalSince1970: through),
                    observationCount: 1, displayID: display, displayName: nil
                ),
                frame: frame
            )
        }
        let image = try makeStructuredImage(seed: 410)
        func makeBuffer() async throws -> (FrameBuffer, FrameRepositoryProbe) {
            let probe = FrameRepositoryProbe(frames: [], image: image, exportedURL: directory.appendingPathComponent("x.jpg"))
            // Scripted times are in 1970; keep retention from pruning them.
            let buffer = try await FrameBuffer(
                retentionPolicy: RetentionPolicy(tiers: [RetentionTier(maxAge: .greatestFiniteMagnitude, minimumSpacing: 0)]),
                storageDirectory: directory, diagnosticsLog: nil,
                frameRepository: probe, historyStorageMode: .allDisk
            )
            try await buffer.beginCaptureSession(at: Date(timeIntervalSince1970: 0))
            return (buffer, probe)
        }
        // Captures go to the legacy display far apart in time, so each one is
        // saved and its own duplicate baseline stays apart from the scripted ones.
        var clock = 1_000.0
        func save(_ upserts: [TimelineEntry], _ buffer: FrameBuffer, _ probe: FrameRepositoryProbe) async {
            await probe.scriptSaveUpserts(upserts)
            clock += 1_000
            await buffer.addFrameSync(image, timestamp: Date(timeIntervalSince1970: clock), display: nil)
            XCTAssertTrue(buffer.timelineProjectionMatchesFullRebuildForTesting())
        }
        func ids(_ buffer: FrameBuffer) -> [UUID] { buffer.getTimelineEntries().map(\.span.id) }

        // A new span that starts before the newest one, though observed later.
        var (buffer, probe) = try await makeBuffer()
        let first = UUID(), early = UUID()
        await save([entry(first, start: 100, through: 100, display: a)], buffer, probe)
        await save([entry(early, start: 50, through: 300, display: b)], buffer, probe)
        XCTAssertEqual(ids(buffer), [early, first])

        // An older span whose start moves past the next span's.
        await save([entry(early, start: 120, through: 400, display: b)], buffer, probe)
        XCTAssertEqual(ids(buffer), [first, early])

        // An older span observed again, but still before the newest row.
        await save([entry(first, start: 100, through: 200, display: a)], buffer, probe)
        XCTAssertEqual(buffer.getFrames().map(\.timestamp.timeIntervalSince1970), [200, 400])

        // The newest span observed earlier than before.
        await save([entry(early, start: 120, through: 150, display: b)], buffer, probe)
        XCTAssertEqual(buffer.getFrames().map(\.timestamp.timeIntervalSince1970), [150, 200])

        // The newest span moving to another display, then to another frame.
        await save([entry(early, start: 120, through: 500, display: a)], buffer, probe)
        await save([entry(early, start: 120, through: 600, display: a, frame: UUID())], buffer, probe)
        XCTAssertFalse(buffer.containsFrame(id: early))

        // A non-newest span tying the display's latest observation. It takes
        // the duplicate baseline because it starts later, which only the full
        // rebuild can tell.
        (buffer, probe) = try await makeBuffer()
        let winner = UUID(), tying = UUID(), other = UUID()
        await save([entry(winner, start: 100, through: 200, display: a, hash: 7)], buffer, probe)
        await save([entry(tying, start: 140, through: 150, display: a, hash: 9)], buffer, probe)
        await save([entry(other, start: 160, through: 160, display: b)], buffer, probe)
        await save([entry(tying, start: 140, through: 200, display: a, hash: 9)], buffer, probe)
        XCTAssertEqual(ids(buffer), [winner, tying, other])

        // A new newest span tying the display's latest observation wins it,
        // so a capture matching it is a duplicate and is not saved.
        (buffer, probe) = try await makeBuffer()
        let x = try makeStructuredImage(seed: 411)
        let y = try makeStructuredImage(seed: 412)
        let xHash = await PerceptualHash.compute(from: x)
        let yHash = await PerceptualHash.compute(from: y)
        XCTAssertNotEqual(xHash, yHash)
        let display = DisplayInfo(id: a, displayID: 1, name: "A")
        await probe.scriptSaveUpserts([entry(UUID(), start: 100, through: 200, display: a, hash: yHash)])
        await buffer.addFrameSync(y, timestamp: Date(timeIntervalSince1970: 199), display: display)
        await probe.scriptSaveUpserts([entry(UUID(), start: 150, through: 200, display: a, hash: xHash)])
        await buffer.addFrameSync(x, timestamp: Date(timeIntervalSince1970: 199.5), display: display)
        XCTAssertTrue(buffer.timelineProjectionMatchesFullRebuildForTesting())
        await buffer.addFrameSync(x, timestamp: Date(timeIntervalSince1970: 199.8), display: display)
        let saves = await probe.saveRequests().count
        XCTAssertEqual(saves, 2)
    }

    /// The comparison the randomized test relies on: times one ULP apart
    /// match even across a microsecond rounding boundary, and a repeated row
    /// is reported even when both timelines repeat it.
    func testTimelineDifferencesToleratesOneULPAndReportsRepeatedRows() {
        func entry(_ id: UUID, start: Double, count: Int = 1) -> TimelineEntry {
            let frame = StoredFrame(
                id: id, timestamp: Date(timeIntervalSince1970: start), hash: 1, displayID: nil, displayName: nil
            )
            return TimelineEntry(
                span: TimelineSpan(
                    id: id, frameID: id, sessionID: id,
                    startedAt: Date(timeIntervalSince1970: start),
                    observedThroughAt: Date(timeIntervalSince1970: start),
                    observationCount: count, displayID: nil, displayName: nil
                ),
                frame: frame
            )
        }
        func roundedMicroseconds(_ entry: TimelineEntry) -> Double {
            (entry.span.startedAt.timeIntervalSince1970 * 1_000_000).rounded()
        }

        // Step by one ULP (about 0.24 µs at this date) to the pair of
        // adjacent times that round to different whole microseconds.
        var time = 1_798_444_800.0
        while (time * 1_000_000).rounded() == (time.nextUp * 1_000_000).rounded() {
            time = time.nextUp
        }
        let a = UUID(), b = UUID()
        let below = entry(a, start: time)
        let above = entry(a, start: time.nextUp)
        XCTAssertNotEqual(below.span.startedAt, above.span.startedAt)
        XCTAssertNotEqual(roundedMicroseconds(below), roundedMicroseconds(above))
        XCTAssertEqual(timelineDifferences([below], [above]), [])

        // Beyond the tolerance, and in any other field, rows must match.
        XCTAssertEqual(timelineDifferences([below], [entry(a, start: time + 0.000_003)]).count, 2)
        XCTAssertEqual(timelineDifferences([below], [entry(a, start: time, count: 2)]).count, 1)
        XCTAssertEqual(timelineDifferences([below], [entry(b, start: time)]).count, 1)

        // A repeated row, on one side or on both.
        let other = entry(b, start: time + 1)
        XCTAssertFalse(timelineDifferences([below, other], [below, other, other]).isEmpty)
        XCTAssertFalse(timelineDifferences([below, other, other], [below, other, other]).isEmpty)
        XCTAssertEqual(timelineDifferences([below, other], [other, below]), [])
    }

    /// What differs between two timelines that should hold the same spans, in
    /// any order. Rows are matched by span ID, which must not repeat. A
    /// durable round trip can move a Date by one ULP, so times may differ by
    /// up to a microsecond; every other compared field must be equal.
    private func timelineDifferences(_ lhs: [TimelineEntry], _ rhs: [TimelineEntry]) -> [String] {
        var differences: [String] = []
        if lhs.count != rhs.count {
            differences.append("row counts \(lhs.count) and \(rhs.count)")
        }
        var rows: [[UUID: TimelineEntry]] = []
        for (name, entries) in [("first", lhs), ("second", rhs)] {
            var byID: [UUID: TimelineEntry] = [:]
            for entry in entries {
                if byID.updateValue(entry, forKey: entry.span.id) != nil {
                    differences.append("\(name) timeline repeats span \(entry.span.id)")
                }
            }
            rows.append(byID)
        }
        let ids = Set(rows[0].keys)
        if ids != Set(rows[1].keys) {
            differences.append("span IDs differ: \(ids.symmetricDifference(rows[1].keys))")
        }
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let left = rows[0][id], let right = rows[1][id] else { continue }
            func exact<Value: Equatable>(_ field: String, _ value: (TimelineEntry) -> Value) {
                if value(left) != value(right) {
                    differences.append("span \(id) \(field): \(value(left)) and \(value(right))")
                }
            }
            exact("frame") { $0.frame.id }
            exact("session") { $0.span.sessionID }
            exact("observation count") { $0.span.observationCount }
            exact("display") { $0.span.displayID }
            exact("hash") { $0.frame.hash }
            for (field, time) in [
                ("start", \TimelineSpan.startedAt), ("observed through", \TimelineSpan.observedThroughAt)
            ] {
                let gap = left.span[keyPath: time].timeIntervalSince(right.span[keyPath: time])
                if abs(gap) > 0.000_001 {
                    differences.append("span \(id) \(field) differs by \(gap) s")
                }
            }
        }
        return differences
    }

    private func makeStructuredImage(seed: Int) throws -> CGImage {
        try XCTUnwrap(
            TestImageFactory.makeImage(width: 64, height: 64) { x, y in
                let band = ((x / 8) + seed) % 2 == 0
                let stripe = ((y / 8) &* (seed + 3)) % 3 == 0
                return band != stripe ? (240, 240, 240) : (10, 10, 10)
            }
        )
    }

    private func executeSQLite(databaseURL: URL, sql: String) throws {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let connection else {
            throw FrameDatabaseError.sqlite("Failed to open test database")
        }
        defer { sqlite3_close(connection) }
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
            throw FrameDatabaseError.sqlite("Failed to prepare version 1 test database")
        }
    }

    private func sqliteFileNames(in directory: URL, baseName: String) throws -> Set<String> {
        Set(
            try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )
            .map(\.lastPathComponent)
            .filter { $0 == baseName || $0.hasPrefix("\(baseName)-") }
        )
    }

    private func readSQLiteDouble(databaseURL: URL, sql: String) throws -> Double {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let connection else {
            throw FrameDatabaseError.sqlite("Failed to open test database")
        }
        defer { sqlite3_close(connection) }

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw FrameDatabaseError.sqlite("Failed to prepare test query")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw FrameDatabaseError.sqlite("Test query returned no row")
        }
        return sqlite3_column_double(statement, 0)
    }

    /// Yields until `condition` holds, failing instead of hanging CI if a
    /// regression means it never does.
    private func yieldUntil(
        _ description: String,
        timeout: Duration = .seconds(5),
        _ condition: () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else {
                XCTFail("Timed out waiting for \(description)")
                throw YieldTimeout()
            }
            await Task.yield()
        }
    }

    private struct YieldTimeout: Error {}

    private func waitForSearchIndexStatus(
        _ buffer: FrameBuffer,
        matching predicate: (SearchIndexStatus) -> Bool
    ) async throws {
        for _ in 0..<100 {
            if predicate(await buffer.searchIndexStatus()) {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for search-index status")
    }
}

private actor BlockingOCRIndexGate {
    private var startedCount = 0
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    func waitForRelease() async {
        startedCount += 1
        guard !isReleased else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilStarted(count: Int) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while startedCount < count {
            guard clock.now < deadline else {
                XCTFail("Timed out waiting for OCR job \(count)")
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func releaseNext() {
        guard !releaseWaiters.isEmpty else { return }
        releaseWaiters.removeFirst().resume()
    }

    func releaseAll() {
        isReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

private actor BlockingMaintenancePayloadLease: FrameRepositoryPayloadLease {
    private let result: FrameRepositoryMaintenanceResult
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []

    init(result: FrameRepositoryMaintenanceResult) {
        self.result = result
    }

    func release() async -> FrameRepositoryMaintenanceResult {
        let waiters = requestWaiters
        requestWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
        return result
    }

    func waitUntilReleaseRequested() async {
        guard releaseContinuation == nil else { return }
        await withCheckedContinuation { continuation in
            requestWaiters.append(continuation)
        }
    }

    func permitRelease() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor FrameRepositoryProbe: FrameRepository {
    struct SaveRequest: Sendable {
        let frame: StoredFrame
        let jpegData: Data
    }

    private var frames: [StoredFrame]
    private var spans: [TimelineEntry]
    private var activeSession: CaptureSession?
    private let image: CGImage
    private let exportedURL: URL
    private let saveOutcome: FrameRepositorySaveOutcome
    private var shouldSuspendFirstSave: Bool
    private var shouldSuspendClear: Bool
    private var shouldSuspendFirstPrune: Bool
    private var shouldSuspendFirstPressure: Bool
    private var shouldSuspendFirstFullImage: Bool
    private var clearFailuresRemaining: Int
    private var beginFailuresRemaining: Int
    private var shouldSuspendNextBegin = false
    private var beginInvocationCount = 0
    private var shouldSuspendNextEnd = false
    private var endInvocationCount = 0
    private var endFailuresRemaining: Int
    private let coalesceExactJPEG: Bool
    /// Returned, one per save, instead of the probe's own effects.
    private var scriptedSaveEffects: [FrameRepositoryEffects] = []
    private var jpegByFrameID: [UUID: Data] = [:]
    private var fullImageRequestIDs: [UUID] = []
    private var exportRequestValues: [(id: UUID, timestamp: Date)] = []
    private var croppedExportTimestampValues: [Date] = []
    private var saveRequestValues: [SaveRequest] = []
    private var prunedFrameIDValues: [UUID] = []
    private var clearInvocations = 0
    private var flushInvocations = 0
    private var endReasonValues: [CaptureSessionEndReason] = []
    private var begunSessionIDValues: [UUID] = []
    private var saveWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var beginWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var endWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var suspendedBeginContinuation: CheckedContinuation<Void, Never>?
    private var suspendedEndContinuation: CheckedContinuation<Void, Never>?
    private var suspendedSaveContinuation: CheckedContinuation<Void, Never>?
    private var clearWaiters: [CheckedContinuation<Void, Never>] = []
    private var suspendedClearContinuation: CheckedContinuation<Void, Never>?
    private var pruneWaiters: [CheckedContinuation<Void, Never>] = []
    private var suspendedPruneContinuation: CheckedContinuation<Void, Never>?
    private var pruneInvocations = 0
    private let pressureResult: FrameRepositoryMaintenanceResult
    private var pressureContinuation: CheckedContinuation<Void, Never>?
    private var pressureWaiters: [CheckedContinuation<Void, Never>] = []
    private var fullImageContinuation: CheckedContinuation<Void, Never>?
    private var fullImageWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        frames: [StoredFrame],
        image: CGImage,
        exportedURL: URL,
        saveOutcome: FrameRepositorySaveOutcome = .volatileFrame,
        suspendFirstSave: Bool = false,
        suspendClear: Bool = false,
        suspendFirstPrune: Bool = false,
        suspendFirstPressure: Bool = false,
        suspendFirstFullImage: Bool = false,
        clearFailures: Int = 0,
        pressureResult: FrameRepositoryMaintenanceResult = .noOp,
        beginFailures: Int = 0,
        endFailures: Int = 0,
        coalesceExactJPEG: Bool = false,
        timeline: [TimelineEntry]? = nil
    ) {
        self.frames = frames
        let historicalSession = CaptureSession(
            id: UUID(),
            startedAt: frames.first?.timestamp ?? Date(timeIntervalSince1970: 0),
            endedAt: frames.last?.timestamp ?? Date(timeIntervalSince1970: 0),
            endReason: .legacyMigration
        )
        self.spans = timeline ?? frames.map { frame in
            TimelineEntry(
                span: TimelineSpan(
                    id: frame.id,
                    frameID: frame.id,
                    sessionID: historicalSession.id,
                    startedAt: frame.timestamp,
                    observedThroughAt: frame.timestamp,
                    observationCount: 1,
                    displayID: frame.displayID,
                    displayName: frame.displayName
                ),
                frame: frame
            )
        }
        self.activeSession = nil
        self.image = image
        self.exportedURL = exportedURL
        self.saveOutcome = saveOutcome
        self.shouldSuspendFirstSave = suspendFirstSave
        self.shouldSuspendClear = suspendClear
        self.shouldSuspendFirstPrune = suspendFirstPrune
        self.shouldSuspendFirstPressure = suspendFirstPressure
        self.shouldSuspendFirstFullImage = suspendFirstFullImage
        self.clearFailuresRemaining = clearFailures
        self.pressureResult = pressureResult
        self.beginFailuresRemaining = beginFailures
        self.endFailuresRemaining = endFailures
        self.coalesceExactJPEG = coalesceExactJPEG
    }

    func cleanupOrphans() {}

    func orderedTimeline() -> [TimelineEntry] {
        spans
    }

    func beginCaptureSession(at startedAt: Date) async throws -> CaptureSession {
        beginInvocationCount += 1
        let beginWaitersToResume = beginWaiters.filter { $0.count <= beginInvocationCount }
        beginWaiters.removeAll { $0.count <= beginInvocationCount }
        for waiter in beginWaitersToResume {
            waiter.continuation.resume()
        }
        if beginFailuresRemaining > 0 {
            beginFailuresRemaining -= 1
            throw FrameRepositoryProbeError.beginFailed
        }
        if shouldSuspendNextBegin {
            shouldSuspendNextBegin = false
            await withCheckedContinuation { continuation in
                suspendedBeginContinuation = continuation
            }
        }
        if activeSession != nil {
            throw FrameRepositoryProbeError.sessionMismatch
        }
        let session = CaptureSession(id: UUID(), startedAt: startedAt, endedAt: nil, endReason: nil)
        activeSession = session
        begunSessionIDValues.append(session.id)
        return session
    }

    func endCaptureSession(
        id: UUID,
        reason: CaptureSessionEndReason
    ) async throws -> FrameRepositoryEffects {
        endInvocationCount += 1
        let endWaitersToResume = endWaiters.filter { $0.count <= endInvocationCount }
        endWaiters.removeAll { $0.count <= endInvocationCount }
        for waiter in endWaitersToResume {
            waiter.continuation.resume()
        }
        if shouldSuspendNextEnd {
            shouldSuspendNextEnd = false
            await withCheckedContinuation { continuation in
                suspendedEndContinuation = continuation
            }
        }
        endReasonValues.append(reason)
        if endFailuresRemaining > 0 {
            endFailuresRemaining -= 1
            throw FrameRepositoryProbeError.endFailed
        }
        guard activeSession?.id == id else {
            throw FrameRepositoryProbeError.sessionMismatch
        }
        activeSession = nil
        return .empty
    }

    func recordEncodedCapture(
        _ frame: StoredFrame,
        jpegData: Data
    ) async -> FrameRepositorySaveResult {
        saveRequestValues.append(SaveRequest(frame: frame, jpegData: jpegData))
        resumeSatisfiedSaveWaiters()
        if shouldSuspendFirstSave {
            shouldSuspendFirstSave = false
            await withCheckedContinuation { continuation in
                suspendedSaveContinuation = continuation
            }
        }
        if !scriptedSaveEffects.isEmpty {
            let effects = scriptedSaveEffects.removeFirst()
            return FrameRepositorySaveResult(
                mutation: .inserted(effects.timelineUpserts[0]),
                outcome: saveOutcome,
                effects: effects
            )
        }
        if coalesceExactJPEG,
           let priorIndex = spans.indices.last,
           jpegByFrameID[spans[priorIndex].frame.id] == jpegData,
           spans[priorIndex].span.displayID == frame.displayID {
            let prior = spans[priorIndex]
            let extended = TimelineSpan(
                id: prior.span.id,
                frameID: prior.span.frameID,
                sessionID: prior.span.sessionID,
                startedAt: prior.span.startedAt,
                observedThroughAt: frame.timestamp,
                observationCount: prior.span.observationCount + 1,
                displayID: prior.span.displayID,
                displayName: frame.displayName ?? prior.span.displayName
            )
            let extendedEntry = TimelineEntry(span: extended, frame: prior.frame)
            spans[priorIndex] = extendedEntry
            var effects = FrameRepositoryEffects.empty
            effects.timelineUpserts = [extendedEntry]
            effects.persistenceEvents = [
                .spanCheckpoint(frameID: extended.frameID)
            ]
            return FrameRepositorySaveResult(
                mutation: .extended(extended),
                outcome: .spanCheckpoint,
                effects: effects
            )
        }
        frames.append(frame)
        let sessionID = activeSession?.id ?? UUID()
        let entry = TimelineEntry(
            span: TimelineSpan(
                id: frame.id,
                frameID: frame.id,
                sessionID: sessionID,
                startedAt: frame.timestamp,
                observedThroughAt: frame.timestamp,
                observationCount: 1,
                displayID: frame.displayID,
                displayName: frame.displayName
            ),
            frame: frame
        )
        spans.append(entry)
        jpegByFrameID[frame.id] = jpegData
        return FrameRepositorySaveResult(
            mutation: .inserted(entry),
            outcome: saveOutcome,
            effects: Self.insertionEffects(for: entry, outcome: saveOutcome)
        )
    }

    /// Mirrors the effects production repositories emit for an accepted
    /// insertion, so FrameBuffer exercises its real effects path.
    private static func insertionEffects(
        for entry: TimelineEntry,
        outcome: FrameRepositorySaveOutcome
    ) -> FrameRepositoryEffects {
        var effects = FrameRepositoryEffects.empty
        effects.timelineUpserts = [entry]
        switch outcome {
        case .durableFrame:
            effects.newlyDurableEntries = [entry]
            effects.persistenceEvents = [
                .durableAnchor(reason: .allDisk, frameID: entry.frame.id)
            ]
        case .volatileFrame:
            effects.persistenceEvents = [.volatileAdmission]
        case .duplicateFrame, .spanCheckpoint, .pressureDrop:
            // Production does not insert a new span for these outcomes, so
            // this insertion path cannot model them faithfully.
            XCTFail("FrameRepositoryProbe only models inserted captures")
        }
        return effects
    }

    func loadFullImage(id: UUID) async -> CGImage {
        fullImageRequestIDs.append(id)
        if shouldSuspendFirstFullImage {
            shouldSuspendFirstFullImage = false
            let waiters = fullImageWaiters
            fullImageWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            await withCheckedContinuation { continuation in
                fullImageContinuation = continuation
            }
        }
        return image
    }

    func loadThumbnail(id: UUID) -> CGImage? {
        image
    }

    func exportFrame(id: UUID, timestamp: Date) -> URL {
        exportRequestValues.append((id: id, timestamp: timestamp))
        return exportedURL
    }

    func exportCroppedImage(_ image: CGImage, timestamp: Date) -> URL {
        croppedExportTimestampValues.append(timestamp)
        return exportedURL
    }

    func pruneSpans(ids: Set<UUID>) async -> FrameRepositoryInvalidation {
        pruneInvocations += 1
        let waiters = pruneWaiters
        pruneWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        if shouldSuspendFirstPrune {
            shouldSuspendFirstPrune = false
            await withCheckedContinuation { continuation in
                suspendedPruneContinuation = continuation
            }
        }
        prunedFrameIDValues.append(contentsOf: ids)
        let candidateFrameIDs = Set(
            spans.lazy.filter { ids.contains($0.span.id) }.map(\.frame.id)
        )
        spans.removeAll { ids.contains($0.span.id) }
        let stillReferenced = Set(spans.map(\.frame.id))
        let removed = candidateFrameIDs.subtracting(stillReferenced)
        frames.removeAll { removed.contains($0.id) }
        for id in removed {
            jpegByFrameID.removeValue(forKey: id)
        }
        return FrameRepositoryInvalidation(spanIDs: ids, finalPhysicalFrameIDs: removed)
    }

    func respondToMemoryPressure(
        _ level: FrameMemoryPressureLevel
    ) async -> FrameRepositoryMaintenanceResult {
        if shouldSuspendFirstPressure {
            shouldSuspendFirstPressure = false
            let waiters = pressureWaiters
            pressureWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            await withCheckedContinuation { continuation in
                pressureContinuation = continuation
            }
        }
        return pressureResult
    }

    func clear() async throws {
        clearInvocations += 1
        let waiters = clearWaiters
        clearWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        if shouldSuspendClear {
            shouldSuspendClear = false
            await withCheckedContinuation { continuation in
                suspendedClearContinuation = continuation
            }
        }
        if clearFailuresRemaining > 0 {
            clearFailuresRemaining -= 1
            throw FrameRepositoryProbeError.clearFailed
        }
        frames.removeAll()
        spans.removeAll()
        activeSession = nil
        jpegByFrameID.removeAll()
    }

    func durableJPEGPayloadBytes() -> Int64 {
        0
    }

    func storageStatistics() -> FrameStorageStatistics {
        .empty
    }

    func flush() {
        flushInvocations += 1
    }

    func fullImageRequests() -> [UUID] {
        fullImageRequestIDs
    }

    func exportRequests() -> [(id: UUID, timestamp: Date)] {
        exportRequestValues
    }

    func croppedExportTimestamps() -> [Date] {
        croppedExportTimestampValues
    }

    func scriptSaveUpserts(_ upserts: [TimelineEntry]) {
        precondition(!upserts.isEmpty, "A scripted save reports its first upsert as the saved entry, so it needs one")
        var effects = FrameRepositoryEffects.empty
        effects.timelineUpserts = upserts
        scriptedSaveEffects.append(effects)
    }

    func saveRequests() -> [SaveRequest] {
        saveRequestValues
    }

    func prunedFrameIDs() -> [UUID] {
        prunedFrameIDValues
    }

    func clearInvocationCount() -> Int {
        clearInvocations
    }

    func flushInvocationCount() -> Int {
        flushInvocations
    }

    func recordedEndReasons() -> [CaptureSessionEndReason] {
        endReasonValues
    }

    func captureSessionIsActive() -> Bool {
        activeSession != nil
    }

    func begunSessionIDs() -> [UUID] {
        begunSessionIDValues
    }

    func currentActiveSession() -> CaptureSession? {
        activeSession
    }

    func setBeginFailures(_ count: Int) {
        beginFailuresRemaining = count
    }

    func suspendNextBegin() {
        shouldSuspendNextBegin = true
    }

    func waitForBeginInvocation(count: Int) async {
        guard beginInvocationCount < count else { return }
        await withCheckedContinuation { continuation in
            beginWaiters.append((count: count, continuation: continuation))
        }
    }

    func resumeSuspendedBegin() {
        let continuation = suspendedBeginContinuation
        suspendedBeginContinuation = nil
        continuation?.resume()
    }

    func suspendNextEnd() {
        shouldSuspendNextEnd = true
    }

    func waitForEndInvocation(count: Int) async {
        guard endInvocationCount < count else { return }
        await withCheckedContinuation { continuation in
            endWaiters.append((count: count, continuation: continuation))
        }
    }

    func resumeSuspendedEnd() {
        let continuation = suspendedEndContinuation
        suspendedEndContinuation = nil
        continuation?.resume()
    }

    func waitForSaveInvocation(count: Int) async {
        guard saveRequestValues.count < count else { return }
        await withCheckedContinuation { continuation in
            saveWaiters.append((count: count, continuation: continuation))
        }
    }

    func resumeSuspendedSave() {
        let continuation = suspendedSaveContinuation
        suspendedSaveContinuation = nil
        continuation?.resume()
    }

    func waitForClearInvocation() async {
        guard clearInvocations == 0 else { return }
        await withCheckedContinuation { continuation in
            clearWaiters.append(continuation)
        }
    }

    func resumeSuspendedClear() {
        let continuation = suspendedClearContinuation
        suspendedClearContinuation = nil
        continuation?.resume()
    }

    func waitForPruneInvocation() async {
        guard pruneInvocations == 0 else { return }
        await withCheckedContinuation { continuation in
            pruneWaiters.append(continuation)
        }
    }

    func resumeSuspendedPrune() {
        let continuation = suspendedPruneContinuation
        suspendedPruneContinuation = nil
        continuation?.resume()
    }

    func waitForPressureInvocation() async {
        guard shouldSuspendFirstPressure == false else {
            await withCheckedContinuation { continuation in
                pressureWaiters.append(continuation)
            }
            return
        }
    }

    func resumeSuspendedPressure() {
        pressureContinuation?.resume()
        pressureContinuation = nil
    }

    func waitForFullImageInvocation() async {
        guard shouldSuspendFirstFullImage else { return }
        await withCheckedContinuation { continuation in
            fullImageWaiters.append(continuation)
        }
    }

    func resumeSuspendedFullImage() {
        fullImageContinuation?.resume()
        fullImageContinuation = nil
    }

    private func resumeSatisfiedSaveWaiters() {
        var pending: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in saveWaiters {
            if saveRequestValues.count >= waiter.count {
                waiter.continuation.resume()
            } else {
                pending.append(waiter)
            }
        }
        saveWaiters = pending
    }
}

nonisolated private final class JPEGEncoderProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let data: Data
    private var invocationCount = 0
    private var ranOnMainThread = false

    init(data: Data) {
        self.data = data
    }

    func encode(image: CGImage, quality: CGFloat) -> Data? {
        lock.lock()
        invocationCount += 1
        ranOnMainThread = ranOnMainThread || Thread.isMainThread
        lock.unlock()
        return data
    }

    func observation() -> (invocationCount: Int, ranOnMainThread: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (invocationCount, ranOnMainThread)
    }
}

nonisolated private final class SequencedJPEGEncoderProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let data: [Data]
    private var nextIndex = 0

    init(data: [Data]) {
        precondition(!data.isEmpty)
        self.data = data
    }

    var invocationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return nextIndex
    }

    func encode(image: CGImage, quality: CGFloat) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let result = data[min(nextIndex, data.count - 1)]
        nextIndex += 1
        return result
    }
}

private extension Array {
    var only: Element? {
        count == 1 ? first : nil
    }
}
