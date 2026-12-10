import XCTest
@testable import JustNow

final class StatusItemCaptureStateTests: XCTestCase {
    func testManualPauseWinsOverSystemBlockersAndStatuses() {
        XCTAssertEqual(
            StatusItemCaptureState.resolve(
                status: .recovering,
                isUserPaused: true,
                blockReason: .screenLocked
            ),
            .pausedManually
        )
    }

    func testLifecycleBlockBeatsRecordingStatus() {
        for blockReason in [CaptureBlockReason.overlay, .sessionInactive, .screenLocked] {
            XCTAssertEqual(
                StatusItemCaptureState.resolve(
                    status: .active,
                    isUserPaused: false,
                    blockReason: blockReason
                ),
                .pausedForSystemReason
            )
        }
    }

    func testPausedByUserStatusWithoutFlagIsNotManual() {
        // The funnel passes isUserPaused separately; `.pausedByUser` reaching
        // the resolver without the flag must not silently read as manual.
        XCTAssertEqual(
            StatusItemCaptureState.resolve(
                status: .pausedByUser,
                isUserPaused: false,
                blockReason: nil
            ),
            .pausedForSystemReason
        )
    }
}
