import XCTest
@testable import JustNow

final class StorageEstimateTests: XCTestCase {
    private let displayID = UUID()

    func testProjectionCopyDistinguishesAllDiskEstimateFromHybridBound() {
        let allDisk = StorageEstimate.projectionKind(for: .allDisk)
        let hybrid = StorageEstimate.projectionKind(for: .hybridRAM(byteCap: 512))

        XCTAssertEqual(allDisk, .allDiskJPEGPayloadEstimate)
        XCTAssertTrue(allDisk.qualifier.contains("not total allocated disk space"))
        XCTAssertEqual(hybrid, .conservativeAllDiskJPEGBound)
        XCTAssertTrue(hybrid.title.contains("Conservative"))
        XCTAssertTrue(hybrid.qualifier.contains("all-disk JPEG bound"))
    }

    private func sample(
        displayID: UUID? = nil,
        jpegPayloadBytes: Int64,
        frameCount: Int
    ) -> FrameStorageSample {
        FrameStorageSample(
            displayID: displayID,
            jpegPayloadBytes: jpegPayloadBytes,
            frameCount: frameCount
        )
    }

    func testMaximumSettingsProjectElevenThousandSevenHundredSixtyOneFramesPerDisplay() {
        let policy = RetentionPolicy.rewindHistory(
            .twentyFourHours,
            captureInterval: 0.25,
            fullDetailWindow: 30 * 60
        )

        // The first tier includes the frame at age zero, then:
        // 30 min × 4 fps + 30 min × 1 fps + 23 hr × 1/30 fps.
        XCTAssertEqual(
            StorageEstimate.projectedFrameCountPerDisplay(
                policy: policy,
                captureInterval: 0.25
            ),
            11_761
        )
    }

    func testEstimateUsesAverageSavedFrameSize() {
        let policy = RetentionPolicy(tiers: [
            RetentionTier(maxAge: 10, minimumSpacing: 0)
        ])

        XCTAssertEqual(
            StorageEstimate.projectedBytes(
                policy: policy,
                captureInterval: 1,
                samples: [sample(displayID: displayID, jpegPayloadBytes: 5_000, frameCount: 10)],
                connectedDisplayIDs: [displayID]
            ),
            5_500
        )
    }

    func testEstimateIncludesEveryDisplay() {
        let policy = RetentionPolicy(tiers: [
            RetentionTier(maxAge: 10, minimumSpacing: 1)
        ])

        let secondDisplayID = UUID()
        XCTAssertEqual(
            StorageEstimate.projectedBytes(
                policy: policy,
                captureInterval: 1,
                samples: [
                    sample(displayID: displayID, jpegPayloadBytes: 5_000, frameCount: 10),
                    sample(displayID: secondDisplayID, jpegPayloadBytes: 10_000, frameCount: 10)
                ],
                connectedDisplayIDs: [displayID, secondDisplayID]
            ),
            16_500
        )
    }

    func testEstimateFallsBackToGlobalAverageForANewDisplay() {
        let policy = RetentionPolicy(tiers: [
            RetentionTier(maxAge: 10, minimumSpacing: 1)
        ])

        XCTAssertEqual(
            StorageEstimate.projectedBytes(
                policy: policy,
                captureInterval: 1,
                samples: [sample(jpegPayloadBytes: 5_000, frameCount: 10)],
                connectedDisplayIDs: [displayID]
            ),
            5_500
        )
    }

    func testEstimateUsesCaptureCadenceWhenItIsSlowerThanTierSpacing() {
        let policy = RetentionPolicy(tiers: [
            RetentionTier(maxAge: 20, minimumSpacing: 1)
        ])

        XCTAssertEqual(
            StorageEstimate.projectedFrameCountPerDisplay(
                policy: policy,
                captureInterval: 5
            ),
            5
        )
    }

    func testFirstTierUsesFloorForCadencesThatDoNotDivideItsDuration() {
        let policy = RetentionPolicy(tiers: [
            RetentionTier(maxAge: 30 * 60, minimumSpacing: 0)
        ])

        XCTAssertEqual(
            StorageEstimate.projectedFrameCountPerDisplay(
                policy: policy,
                captureInterval: 1.75
            ),
            1_029
        )
    }

    func testFalloffSpacingRoundsUpToWholeCaptureSteps() {
        let policy = RetentionPolicy(tiers: [
            RetentionTier(maxAge: 10, minimumSpacing: 0),
            RetentionTier(maxAge: 29, minimumSpacing: 5)
        ])

        XCTAssertEqual(
            StorageEstimate.projectedFrameCountPerDisplay(
                policy: policy,
                captureInterval: 4.75
            ),
            5
        )
    }

    func testEstimateWaitsForEnoughSavedFrames() {
        let policy = RetentionPolicy(tiers: [
            RetentionTier(maxAge: 10, minimumSpacing: 1)
        ])

        XCTAssertNil(
            StorageEstimate.projectedBytes(
                policy: policy,
                captureInterval: 1,
                samples: [sample(
                    jpegPayloadBytes: 9_000,
                    frameCount: StorageEstimate.minimumSampleFrameCount - 1
                )],
                connectedDisplayIDs: [displayID]
            )
        )
    }

    func testEstimateRejectsEmptyStorage() {
        let policy = RetentionPolicy(tiers: [
            RetentionTier(maxAge: 10, minimumSpacing: 1)
        ])

        XCTAssertNil(
            StorageEstimate.projectedBytes(
                policy: policy,
                captureInterval: 1,
                samples: [sample(
                    jpegPayloadBytes: 0,
                    frameCount: StorageEstimate.minimumSampleFrameCount
                )],
                connectedDisplayIDs: [displayID]
            )
        )
    }

    func testEstimateRejectsMissingDisplaysAndEmptyPolicies() {
        let policy = RetentionPolicy(tiers: [
            RetentionTier(maxAge: 10, minimumSpacing: 1)
        ])

        XCTAssertNil(
            StorageEstimate.projectedBytes(
                policy: policy,
                captureInterval: 1,
                samples: [sample(jpegPayloadBytes: 5_000, frameCount: 10)],
                connectedDisplayIDs: []
            )
        )
        XCTAssertNil(
            StorageEstimate.projectedBytes(
                policy: RetentionPolicy(tiers: []),
                captureInterval: 1,
                samples: [sample(jpegPayloadBytes: 5_000, frameCount: 10)],
                connectedDisplayIDs: [displayID]
            )
        )
    }

    func testEstimateRejectsValuesThatWouldOverflowInt64() {
        let policy = RetentionPolicy(tiers: [
            RetentionTier(maxAge: 10, minimumSpacing: 0)
        ])

        XCTAssertNil(
            StorageEstimate.projectedBytes(
                policy: policy,
                captureInterval: 0.25,
                samples: [sample(jpegPayloadBytes: .max, frameCount: 10)],
                connectedDisplayIDs: (0..<10).map { _ in UUID() }
            )
        )
    }

    func testProjectedFrameCountSaturatesInsteadOfOverflowingInt() {
        let policy = RetentionPolicy(tiers: [
            RetentionTier(maxAge: .greatestFiniteMagnitude, minimumSpacing: 0)
        ])

        XCTAssertEqual(
            StorageEstimate.projectedFrameCountPerDisplay(
                policy: policy,
                captureInterval: 0.25
            ),
            Int.max
        )
    }

    @MainActor
    func testProjectedFrameCountMatchesSimulatedSteadyStateRetention() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let intervals: [TimeInterval] = [1.0, 2.0, 5.0]

        for option in [RewindHistoryOption.thirtyMinutes, .twoHours] {
            for window in [RecentTimelineWindow.fiveMinutes, .fifteenMinutes] {
                var previousCount = Int.max
                for interval in intervals {
                    let policy = RetentionPolicy.rewindHistory(
                        option,
                        captureInterval: interval,
                        fullDetailWindow: window.rawValue
                    )
                    let projected = StorageEstimate.projectedFrameCountPerDisplay(
                        policy: policy,
                        captureInterval: interval
                    )
                    XCTAssertLessThanOrEqual(
                        projected,
                        previousCount,
                        "Projected count must be non-increasing as capture interval slows"
                    )
                    previousCount = projected

                    let totalSeconds = option.retainedDuration
                    let stepCount = Int(floor(totalSeconds / interval))
                    let frames = (0...stepCount).map { step in
                        let age = totalSeconds - Double(step) * interval
                        return StoredFrame(
                            id: UUID(),
                            timestamp: now.addingTimeInterval(-age),
                            hash: UInt64(step + 1),
                            displayID: displayID,
                            displayName: nil
                        )
                    }
                    let manager = RetentionManager(policy: policy)
                    let pruned = manager.framesToPrune(frames: frames, currentTime: now)
                    let actualKept = frames.count - pruned.count
                    // Projected upper bound should track simulated steady-state
                    // retention closely (within tier-boundary rounding).
                    let tierAllowance = policy.tiers.count * 2
                    XCTAssertLessThanOrEqual(
                        abs(projected - actualKept),
                        tierAllowance,
                        "Estimate \(projected) drifted from simulated retention \(actualKept) for \(option)/\(window)@\(interval)s"
                    )
                }
            }
        }
    }
}
