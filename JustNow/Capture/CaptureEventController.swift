import Foundation
import os.log

private let captureLogger = Logger(subsystem: "sg.tk.JustNow", category: "Capture")

struct CaptureEventContext {
    let hasCaptureManager: Bool
    let isCapturing: Bool
    let isSetupCaptureInProgress: Bool
    let hasPendingStart: Bool
    let isOverlayVisible: Bool
}

@MainActor
final class CaptureEventController {
    private var lifecycle = CaptureLifecycleState()
    private let context: () -> CaptureEventContext
    private let scheduleStart: (CaptureStartRequest) -> Void
    private let cancelPendingStart: () -> Void
    private let scheduleStop: (CaptureStopRequest) -> Void
    private let updateStatus: (CaptureStatus) -> Void
    private let enableBlackFrameFilter: (TimeInterval) -> Void
    private let endForegroundActivity: () -> Void
    private let updatePauseMenu: (Bool) -> Void
    private let logger: (String) -> Void

    init(
        context: @escaping () -> CaptureEventContext,
        scheduleStart: @escaping (CaptureStartRequest) -> Void,
        cancelPendingStart: @escaping () -> Void,
        scheduleStop: @escaping (CaptureStopRequest) -> Void,
        updateStatus: @escaping (CaptureStatus) -> Void,
        enableBlackFrameFilter: @escaping (TimeInterval) -> Void,
        endForegroundActivity: @escaping () -> Void,
        updatePauseMenu: @escaping (Bool) -> Void,
        logger: ((String) -> Void)? = nil
    ) {
        self.context = context
        self.scheduleStart = scheduleStart
        self.cancelPendingStart = cancelPendingStart
        self.scheduleStop = scheduleStop
        self.updateStatus = updateStatus
        self.enableBlackFrameFilter = enableBlackFrameFilter
        self.endForegroundActivity = endForegroundActivity
        self.updatePauseMenu = updatePauseMenu
        self.logger = logger ?? { message in
            captureLogger.info("\(message, privacy: .public)")
            DiagnosticsLog.shared.log("Capture", message)
        }
    }

    var isUserPaused: Bool {
        lifecycle.isUserPaused
    }

    func canStartCapture() -> Bool {
        lifecycle.canStartCapture(isOverlayVisible: context().isOverlayVisible)
    }

    func blockReason(includeOverlay: Bool = true) -> CaptureBlockReason? {
        lifecycle.blockReason(
            isOverlayVisible: context().isOverlayVisible,
            includeOverlay: includeOverlay
        )
    }

    func blockedStatus(includeOverlay: Bool = true) -> CaptureStatus? {
        blockReason(includeOverlay: includeOverlay)?.status
    }

    func blockedSessionEndReason(includeOverlay: Bool = true) -> CaptureSessionEndReason {
        blockReason(includeOverlay: includeOverlay)?.sessionEndReason ?? .paused
    }

    func handleSleep() {
        let current = context()
        lifecycle.noteSleep(shouldResumeCapture: hasActiveOrPendingResumeIntent(current))
        cancelPendingStart()
        scheduleStop(
            CaptureStopRequest(
                status: .sleeping,
                logMessage: "Capture paused for system sleep",
                sessionEndReason: .sleep
            )
        )
    }

    func handleWake() {
        lifecycle.consumeSleepResume()
        enableBlackFrameFilter(5)
        scheduleResume(reason: "system wake")
    }

    func handleScreenSleep() {
        let current = context()
        lifecycle.noteSleep(shouldResumeCapture: hasActiveOrPendingResumeIntent(current))
        cancelPendingStart()
        scheduleStop(
            CaptureStopRequest(
                status: .screenOff,
                logMessage: "Capture paused for screen sleep",
                sessionEndReason: .screenSleep
            )
        )
    }

    func handleScreenWake() {
        lifecycle.consumeSleepResume()
        enableBlackFrameFilter(5)
        scheduleResume(reason: "screen wake")
    }

    func handleScreenLock() {
        let current = context()
        let shouldResumeCaptureAfterLock =
            current.isCapturing
            || current.isSetupCaptureInProgress
            || current.hasPendingStart
            || lifecycle.wasCapturingBeforeSleep
            || (lifecycle.isPausedForOverlay && lifecycle.wasCapturingBeforeOverlay)
            || (lifecycle.isPausedForSession && lifecycle.wasCapturingBeforeSession)
        _ = lifecycle.pauseForLock(
            captureWasActive: current.isCapturing
                || current.isSetupCaptureInProgress
                || current.hasPendingStart,
            shouldResumeCapture: shouldResumeCaptureAfterLock
        )
        cancelPendingStart()
        scheduleStop(
            CaptureStopRequest(
                status: .screenLocked,
                logMessage: "Capture paused because the screen locked",
                sessionEndReason: .screenLock
            )
        )
    }

    func handleScreenUnlock() {
        // Always resume: launch-while-locked never calls pauseForLock.
        _ = lifecycle.resumeAfterLock()
        enableBlackFrameFilter(5)
        scheduleResume(reason: "screen unlock")
    }

    func retryResumeUntilUnlocked() {
        scheduleStart(
            CaptureStartRequest(
                status: .screenLocked,
                initialDelay: .seconds(2),
                attempt: CaptureStartAttempt(
                    successMessage: "Capture resumed after waiting for unlock",
                    failurePrefix: "Failed to resume capture after waiting for unlock",
                    failureStatus: .error
                ),
                retry: CaptureStartRetryPolicy(
                    delay: .seconds(3),
                    attempt: CaptureStartAttempt(
                        successMessage: "Capture resumed on retry",
                        failurePrefix: "Retry also failed",
                        failureStatus: .failed
                    )
                )
            )
        )
    }

    func handleSessionResignActive() {
        let current = context()
        let shouldResumeCaptureAfterSession =
            current.isCapturing
            || current.isSetupCaptureInProgress
            || current.hasPendingStart
            || lifecycle.wasCapturingBeforeSleep
            || (lifecycle.isPausedForOverlay && lifecycle.wasCapturingBeforeOverlay)
            || hasLockResumeIntent
        let shouldStopCapture = lifecycle.pauseForSession(
            captureWasActive: current.isCapturing
                || current.isSetupCaptureInProgress
                || current.hasPendingStart,
            shouldResumeCapture: shouldResumeCaptureAfterSession
        )
        cancelPendingStart()

        guard shouldStopCapture else { return }
        scheduleStop(
            CaptureStopRequest(
                status: .sessionInactive,
                logMessage: "Capture paused because the login session resigned active",
                sessionEndReason: .sessionInactive
            )
        )
    }

    func handleSessionBecomeActive() {
        guard lifecycle.resumeAfterSession() else { return }

        enableBlackFrameFilter(5)
        scheduleResume(reason: "session active")
    }

    func handleUnexpectedStop() {
        guard lifecycle.shouldRestartAfterUnexpectedStop(isOverlayVisible: context().isOverlayVisible) else { return }
        logger("Capture stopped unexpectedly, attempting restart...")
        endForegroundActivity()
        // A transient OS failure (e.g. macOS beta TCC blips while the screen is
        // locked) can outlive the first restart attempt; retry once more with a
        // longer delay before giving up and stranding capture in "Stopped".
        scheduleStart(
            CaptureStartRequest(
                status: .restarting,
                initialDelay: .seconds(2),
                attempt: CaptureStartAttempt(
                    successMessage: "Capture restarted successfully",
                    failurePrefix: "Failed to restart capture",
                    failureStatus: .stopped
                ),
                retry: CaptureStartRetryPolicy(
                    delay: .seconds(15),
                    attempt: CaptureStartAttempt(
                        successMessage: "Capture restarted on delayed retry",
                        failurePrefix: "Delayed restart retry also failed",
                        failureStatus: .stopped
                    )
                )
            )
        )
    }

    func toggleCapturePause() {
        let isUserPaused = lifecycle.toggleUserPause()
        updatePauseMenu(isUserPaused)

        let current = context()
        guard current.hasCaptureManager else {
            updateStatus(isUserPaused ? .pausedByUser : .starting)
            return
        }

        if isUserPaused {
            cancelPendingStart()
            scheduleStop(
                CaptureStopRequest(
                    status: .pausedByUser,
                    logMessage: "Capture paused by user",
                    sessionEndReason: .paused
                )
            )
            return
        }

        enableBlackFrameFilter(2)
        scheduleResume(reason: "manual resume")
    }

    func handleOverlayVisibilityChanged(isVisible: Bool) {
        if isVisible {
            pauseCaptureForOverlay()
        } else {
            resumeCaptureAfterOverlay()
        }
    }

    private func pauseCaptureForOverlay() {
        let current = context()
        let shouldResumeCaptureAfterOverlay =
            current.isCapturing
            || current.isSetupCaptureInProgress
            || current.hasPendingStart
            || lifecycle.wasCapturingBeforeSleep
            || (lifecycle.isPausedForSession && lifecycle.wasCapturingBeforeSession)
            || hasLockResumeIntent
        let shouldStopCapture = lifecycle.pauseForOverlay(
            captureWasActive: current.isCapturing
                || current.isSetupCaptureInProgress
                || current.hasPendingStart,
            shouldResumeCapture: shouldResumeCaptureAfterOverlay
        )
        cancelPendingStart()

        guard shouldStopCapture else { return }
        scheduleStop(
            CaptureStopRequest(
                status: .pausedForOverlay,
                logMessage: "Capture paused while overlay is visible",
                sessionEndReason: .overlay
            )
        )
    }

    private func resumeCaptureAfterOverlay() {
        guard lifecycle.resumeAfterOverlay() else { return }

        scheduleStart(
            CaptureStartRequest(
                status: .resuming,
                includeOverlayInBlockedStatus: false,
                attempt: CaptureStartAttempt(
                    successMessage: "Capture resumed after overlay",
                    failurePrefix: "Failed to resume capture after overlay",
                    failureStatus: .error
                )
            )
        )
    }

    private var hasLockResumeIntent: Bool {
        lifecycle.isPausedForLock && lifecycle.wasCapturingBeforeLock
    }

    private func hasActiveOrPendingResumeIntent(_ current: CaptureEventContext) -> Bool {
        current.isCapturing
            || current.isSetupCaptureInProgress
            || current.hasPendingStart
            || (lifecycle.isPausedForOverlay && lifecycle.wasCapturingBeforeOverlay)
            || (lifecycle.isPausedForSession && lifecycle.wasCapturingBeforeSession)
            || hasLockResumeIntent
    }

    private func scheduleResume(reason: String) {
        scheduleStart(
            CaptureStartRequest(
                status: .resuming,
                initialDelay: .seconds(2),
                attempt: CaptureStartAttempt(
                    successMessage: "Capture resumed after \(reason)",
                    failurePrefix: "Failed to resume capture after \(reason)",
                    failureStatus: .error
                ),
                retry: CaptureStartRetryPolicy(
                    delay: .seconds(3),
                    attempt: CaptureStartAttempt(
                        successMessage: "Capture resumed on retry",
                        failurePrefix: "Retry also failed",
                        failureStatus: .failed
                    )
                )
            )
        )
    }
}
