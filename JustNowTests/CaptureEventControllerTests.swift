import XCTest
@testable import JustNow

@MainActor
final class CaptureEventControllerTests: XCTestCase {
    func testHandleSessionBecomeActiveSchedulesResumeAfterPriorPause() {
        let recorder = CaptureEventControllerRecorder(context: makeContext(isCapturing: true))
        let controller = recorder.makeController()

        controller.handleSessionResignActive()
        XCTAssertEqual(recorder.events, ["cancelPendingStart", "stop:Session Inactive"])
        recorder.clearEvents()
        recorder.context = makeContext()

        controller.handleSessionBecomeActive()

        XCTAssertEqual(recorder.events, ["filter:5.0", "start:Resuming..."])
        XCTAssertEqual(recorder.startRequests.count, 1)
        XCTAssertEqual(recorder.startRequests[0].attempt.successMessage, "Capture resumed after session active")
        XCTAssertEqual(recorder.startRequests[0].retry?.delay, .seconds(3))
    }

    func testSessionResignStopsDeferredCoordinatorRecovery() {
        let recorder = CaptureEventControllerRecorder(context: makeContext(hasPendingStart: true))
        let controller = recorder.makeController()

        controller.handleSessionResignActive()

        XCTAssertEqual(recorder.events, ["cancelPendingStart", "stop:Session Inactive"])
    }

    func testOverlayPauseStopsDeferredCoordinatorAndLaunchSetupRecovery() {
        let contexts = [
            makeContext(hasPendingStart: true, isOverlayVisible: true),
            makeContext(
                hasCaptureManager: false,
                isSetupCaptureInProgress: true,
                isOverlayVisible: true
            )
        ]
        for context in contexts {
            let recorder = CaptureEventControllerRecorder(context: context)
            let controller = recorder.makeController()

            controller.handleOverlayVisibilityChanged(isVisible: true)

            XCTAssertEqual(
                recorder.events,
                ["cancelPendingStart", "stop:Paused (Overlay)"],
                "\(context)"
            )
        }
    }

    func testCorrectiveStopReasonPreservesOverlayAndSessionBlockers() {
        let overlayRecorder = CaptureEventControllerRecorder(
            context: makeContext(isCapturing: true, isOverlayVisible: true)
        )
        let overlayController = overlayRecorder.makeController()
        overlayController.handleOverlayVisibilityChanged(isVisible: true)
        XCTAssertEqual(overlayController.blockedSessionEndReason(), .overlay)

        let sessionRecorder = CaptureEventControllerRecorder(context: makeContext(isCapturing: true))
        let sessionController = sessionRecorder.makeController()
        sessionController.handleSessionResignActive()
        XCTAssertEqual(sessionController.blockedSessionEndReason(), .sessionInactive)
    }

    func testWakePreservesResumeIntentWhileLaunchSetupIsInProgress() {
        let recorder = CaptureEventControllerRecorder(
            context: makeContext(hasCaptureManager: false, isSetupCaptureInProgress: true)
        )
        let controller = recorder.makeController()

        controller.handleWake()

        XCTAssertEqual(recorder.events, ["filter:5.0", "start:Resuming..."])
        XCTAssertEqual(recorder.startRequests.count, 1)
    }

    func testToggleCapturePauseWithoutCaptureManagerUpdatesPauseMenuAndStatus() {
        let recorder = CaptureEventControllerRecorder(context: makeContext(hasCaptureManager: false))
        let controller = recorder.makeController()

        controller.toggleCapturePause()
        controller.toggleCapturePause()

        XCTAssertEqual(
            recorder.events,
            [
                "pauseMenu:true",
                "status:Paused (User)",
                "pauseMenu:false",
                "status:Starting..."
            ]
        )
    }

    func testScreenLockBlocksStartUntilUnlock() {
        let recorder = CaptureEventControllerRecorder(context: makeContext(isCapturing: true))
        let controller = recorder.makeController()

        controller.handleScreenLock()
        XCTAssertEqual(recorder.events, ["cancelPendingStart", "stop:Screen Locked"])
        XCTAssertFalse(controller.canStartCapture())
        XCTAssertEqual(controller.blockedStatus(), .screenLocked)
        XCTAssertEqual(controller.blockedSessionEndReason(), .screenLock)

        recorder.clearEvents()
        recorder.context = makeContext()
        controller.handleWake()
        XCTAssertFalse(controller.canStartCapture())
        XCTAssertEqual(controller.blockedStatus(), .screenLocked)
        XCTAssertEqual(recorder.events, ["filter:5.0", "start:Resuming..."])

        recorder.clearEvents()
        controller.handleScreenUnlock()
        XCTAssertTrue(controller.canStartCapture())
        XCTAssertEqual(recorder.events, ["filter:5.0", "start:Resuming..."])
    }

    func testLockThenOverlayResumesWhenOverlayCloses() {
        let recorder = CaptureEventControllerRecorder(context: makeContext(isCapturing: true))
        let controller = recorder.makeController()

        controller.handleScreenLock()
        recorder.context = makeContext(isOverlayVisible: true)
        controller.handleOverlayVisibilityChanged(isVisible: true)

        recorder.clearEvents()
        controller.handleScreenUnlock()
        XCTAssertFalse(controller.canStartCapture())
        XCTAssertEqual(controller.blockedStatus(), .pausedForOverlay)

        recorder.clearEvents()
        recorder.context = makeContext()
        controller.handleOverlayVisibilityChanged(isVisible: false)

        XCTAssertEqual(recorder.events, ["start:Resuming..."])
        XCTAssertEqual(
            recorder.startRequests.last?.attempt.successMessage,
            "Capture resumed after overlay"
        )
    }

    func testLockThenSessionResignResumesWhenSessionBecomesActive() {
        let recorder = CaptureEventControllerRecorder(context: makeContext(isCapturing: true))
        let controller = recorder.makeController()

        controller.handleScreenLock()
        recorder.context = makeContext()
        controller.handleSessionResignActive()

        recorder.clearEvents()
        controller.handleScreenUnlock()
        XCTAssertFalse(controller.canStartCapture())
        XCTAssertEqual(controller.blockedStatus(), .sessionInactive)

        recorder.clearEvents()
        controller.handleSessionBecomeActive()

        XCTAssertEqual(recorder.events, ["filter:5.0", "start:Resuming..."])
        XCTAssertEqual(
            recorder.startRequests.last?.attempt.successMessage,
            "Capture resumed after session active"
        )
    }

    func testRetryResumeUntilUnlockedKeepsLockedStatus() {
        let recorder = CaptureEventControllerRecorder(context: makeContext())
        let controller = recorder.makeController()

        controller.retryResumeUntilUnlocked()

        XCTAssertEqual(recorder.events, ["start:Screen Locked"])
        XCTAssertEqual(recorder.startRequests.count, 1)
        XCTAssertEqual(recorder.startRequests[0].status, .screenLocked)
        XCTAssertEqual(recorder.startRequests[0].initialDelay, .seconds(2))
        XCTAssertEqual(recorder.startRequests[0].retry?.delay, .seconds(3))
        XCTAssertEqual(recorder.startRequests[0].attempt.failureStatus, .error)
        XCTAssertEqual(recorder.startRequests[0].retry?.attempt.failureStatus, .failed)
    }

    func testHandleScreenUnlockSchedulesResumeWithRetry() {
        let recorder = CaptureEventControllerRecorder(context: makeContext())
        let controller = recorder.makeController()

        controller.handleScreenUnlock()

        XCTAssertEqual(recorder.events, ["filter:5.0", "start:Resuming..."])
        XCTAssertEqual(recorder.startRequests.count, 1)
        XCTAssertEqual(recorder.startRequests[0].attempt.successMessage, "Capture resumed after screen unlock")
        XCTAssertEqual(recorder.startRequests[0].retry?.delay, .seconds(3))
    }

    func testHandleUnexpectedStopRestartsAndEndsForegroundActivity() {
        let recorder = CaptureEventControllerRecorder(context: makeContext())
        let controller = recorder.makeController()

        controller.handleUnexpectedStop()

        XCTAssertEqual(
            recorder.events,
            [
                "log:Capture stopped unexpectedly, attempting restart...",
                "endForegroundActivity",
                "start:Restarting..."
            ]
        )
        XCTAssertEqual(recorder.startRequests[0].attempt.successMessage, "Capture restarted successfully")
    }

    func testSeededLifecycleSequenceRespectsBlockingAndConsistencyInvariants() {
        var rng = SeededGenerator(seed: 0xCA97_0123)
        var isCapturing = true
        var isOverlayVisible = false
        var isLocked = false
        var isSessionInactive = false
        var isAsleep = false
        var hasPendingStart = false
        var expectedUserPaused = false

        var controller: CaptureEventController!
        controller = CaptureEventController(
            context: {
                CaptureEventContext(
                    hasCaptureManager: true,
                    isCapturing: isCapturing,
                    isSetupCaptureInProgress: false,
                    hasPendingStart: hasPendingStart,
                    isOverlayVisible: isOverlayVisible
                )
            },
            scheduleStart: { _ in
                hasPendingStart = true
                if controller.canStartCapture() {
                    isCapturing = true
                    hasPendingStart = false
                } else {
                    hasPendingStart = false
                }
            },
            cancelPendingStart: {
                hasPendingStart = false
            },
            scheduleStop: { _ in
                isCapturing = false
            },
            updateStatus: { _ in },
            enableBlackFrameFilter: { _ in },
            endForegroundActivity: {},
            updatePauseMenu: { _ in },
            logger: { _ in }
        )

        for step in 0..<400 {
            switch rng.next() % 11 {
            case 0:
                expectedUserPaused.toggle()
                controller.toggleCapturePause()
            case 1:
                isOverlayVisible.toggle()
                controller.handleOverlayVisibilityChanged(isVisible: isOverlayVisible)
            case 2:
                isLocked = true
                controller.handleScreenLock()
            case 3:
                isLocked = false
                controller.handleScreenUnlock()
            case 4:
                isSessionInactive = true
                controller.handleSessionResignActive()
            case 5:
                isSessionInactive = false
                controller.handleSessionBecomeActive()
            case 6:
                isAsleep = true
                controller.handleSleep()
            case 7:
                isAsleep = false
                controller.handleWake()
            case 8:
                isAsleep = true
                controller.handleScreenSleep()
            case 9:
                isAsleep = false
                controller.handleScreenWake()
            default:
                if isCapturing {
                    isCapturing = false
                    controller.handleUnexpectedStop()
                }
            }

            let isAnyBlockerActive = expectedUserPaused || isOverlayVisible || isLocked || isSessionInactive
            XCTAssertEqual(controller.isUserPaused, expectedUserPaused, "step \(step)")
            XCTAssertEqual(controller.canStartCapture(), !isAnyBlockerActive, "step \(step)")
            if isAnyBlockerActive {
                XCTAssertFalse(isCapturing, "Must never remain capturing while blocked (step \(step))")
                let reason = controller.blockReason()
                XCTAssertNotNil(reason, "step \(step)")
                XCTAssertEqual(controller.blockedStatus(), reason?.status, "step \(step)")
                XCTAssertEqual(controller.blockedSessionEndReason(), reason?.sessionEndReason, "step \(step)")
                if expectedUserPaused {
                    XCTAssertEqual(reason, .userPaused, "Manual pause must beat all system blockers (step \(step))")
                }
            } else {
                XCTAssertNil(controller.blockReason(), "step \(step)")
                XCTAssertNil(controller.blockedStatus(), "step \(step)")
                if !isAsleep {
                    XCTAssertTrue(isCapturing, "Capture must resume once all gates clear (step \(step))")
                }
            }
        }
    }

    func testScreenSleepThenSessionResignResumesAfterWakeAndSessionActive() {
        var isCapturing = true
        var controller: CaptureEventController!
        controller = CaptureEventController(
            context: {
                self.makeContext(isCapturing: isCapturing)
            },
            scheduleStart: { _ in
                if controller.canStartCapture() {
                    isCapturing = true
                }
            },
            cancelPendingStart: {},
            scheduleStop: { _ in
                isCapturing = false
            },
            updateStatus: { _ in },
            enableBlackFrameFilter: { _ in },
            endForegroundActivity: {},
            updatePauseMenu: { _ in },
            logger: { _ in }
        )

        controller.handleScreenSleep()
        XCTAssertFalse(isCapturing)

        controller.handleSessionResignActive()
        XCTAssertFalse(isCapturing)

        controller.handleScreenWake()
        XCTAssertFalse(isCapturing, "Session is still inactive after screen wake")

        controller.handleSessionBecomeActive()
        XCTAssertTrue(isCapturing, "Capture must resume once session becomes active after screen sleep + wake")
    }

    func testSystemSleepThenScreenLockResumesAfterWakeAndUnlock() {
        var isCapturing = true
        var controller: CaptureEventController!
        controller = CaptureEventController(
            context: {
                self.makeContext(isCapturing: isCapturing)
            },
            scheduleStart: { _ in
                if controller.canStartCapture() {
                    isCapturing = true
                }
            },
            cancelPendingStart: {},
            scheduleStop: { _ in
                isCapturing = false
            },
            updateStatus: { _ in },
            enableBlackFrameFilter: { _ in },
            endForegroundActivity: {},
            updatePauseMenu: { _ in },
            logger: { _ in }
        )

        controller.handleSleep()
        XCTAssertFalse(isCapturing)

        controller.handleScreenLock()
        XCTAssertFalse(isCapturing)

        controller.handleWake()
        XCTAssertFalse(isCapturing, "Screen is still locked after system wake")

        controller.handleScreenUnlock()
        XCTAssertTrue(isCapturing, "Capture must resume once screen unlocks after system sleep + wake")
    }

    private func makeContext(
        hasCaptureManager: Bool = true,
        isCapturing: Bool = false,
        isSetupCaptureInProgress: Bool = false,
        hasPendingStart: Bool = false,
        isOverlayVisible: Bool = false
    ) -> CaptureEventContext {
        CaptureEventContext(
            hasCaptureManager: hasCaptureManager,
            isCapturing: isCapturing,
            isSetupCaptureInProgress: isSetupCaptureInProgress,
            hasPendingStart: hasPendingStart,
            isOverlayVisible: isOverlayVisible
        )
    }
}

@MainActor
private final class CaptureEventControllerRecorder {
    var context: CaptureEventContext
    private(set) var events: [String] = []
    private(set) var startRequests: [CaptureStartRequest] = []
    private var retainedController: CaptureEventController?

    init(context: CaptureEventContext) {
        self.context = context
    }

    func clearEvents() {
        events.removeAll()
    }

    func makeController() -> CaptureEventController {
        let controller = CaptureEventController(
            context: { self.context },
            scheduleStart: { request in
                self.events.append("start:\(request.status.displayText)")
                self.startRequests.append(request)
            },
            cancelPendingStart: {
                self.events.append("cancelPendingStart")
            },
            scheduleStop: { request in
                self.events.append("stop:\(request.status.displayText)")
            },
            updateStatus: { status in
                self.events.append("status:\(status.displayText)")
            },
            enableBlackFrameFilter: { frameCount in
                self.events.append("filter:\(frameCount)")
            },
            endForegroundActivity: {
                self.events.append("endForegroundActivity")
            },
            updatePauseMenu: { isPaused in
                self.events.append("pauseMenu:\(isPaused)")
            },
            logger: { message in
                self.events.append("log:\(message)")
            }
        )
        retainedController = controller
        return controller
    }
}
