struct CaptureLifecycleState {
    private(set) var isUserPaused = false
    private(set) var wasCapturingBeforeOverlay = false
    private(set) var isPausedForOverlay = false
    private(set) var wasCapturingBeforeSession = false
    private(set) var isPausedForSession = false
    private(set) var wasCapturingBeforeLock = false
    private(set) var isPausedForLock = false
    private(set) var wasCapturingBeforeSleep = false

    func canStartCapture(isOverlayVisible: Bool) -> Bool {
        blockReason(isOverlayVisible: isOverlayVisible) == nil
    }

    func blockReason(isOverlayVisible: Bool, includeOverlay: Bool = true) -> CaptureBlockReason? {
        if isUserPaused {
            return .userPaused
        }
        if includeOverlay, isPausedForOverlay || isOverlayVisible {
            return .overlay
        }
        if isPausedForSession {
            return .sessionInactive
        }
        if isPausedForLock {
            return .screenLocked
        }
        return nil
    }

    func blockedStatus(isOverlayVisible: Bool, includeOverlay: Bool = true) -> CaptureStatus? {
        blockReason(isOverlayVisible: isOverlayVisible, includeOverlay: includeOverlay)?.status
    }

    func shouldRestartAfterUnexpectedStop(isOverlayVisible: Bool) -> Bool {
        canStartCapture(isOverlayVisible: isOverlayVisible)
    }

    mutating func toggleUserPause() -> Bool {
        isUserPaused.toggle()
        if isUserPaused {
            wasCapturingBeforeSleep = false
        } else {
            // A blocked start request is consumed, so keep explicit resume
            // intent with each temporary pause owner until its gate clears.
            if isPausedForOverlay { wasCapturingBeforeOverlay = true }
            if isPausedForSession { wasCapturingBeforeSession = true }
            if isPausedForLock { wasCapturingBeforeLock = true }
        }
        return isUserPaused
    }

    /// Remembers active or pending capture across system/screen sleep so a
    /// subsequent session resign or lock while asleep does not lose resume intent.
    mutating func noteSleep(shouldResumeCapture: Bool) {
        if shouldResumeCapture, !isUserPaused {
            wasCapturingBeforeSleep = true
        }
    }

    /// Propagates sleep resume intent into any temporary blockers still active
    /// when wake arrives, then clears the sleep flag.
    mutating func consumeSleepResume() {
        guard wasCapturingBeforeSleep else { return }
        wasCapturingBeforeSleep = false
        guard !isUserPaused else { return }
        if isPausedForOverlay { wasCapturingBeforeOverlay = true }
        if isPausedForSession { wasCapturingBeforeSession = true }
        if isPausedForLock { wasCapturingBeforeLock = true }
    }

    mutating func pauseForSession(captureWasActive: Bool, shouldResumeCapture: Bool) -> Bool {
        guard !isPausedForSession else { return false }
        isPausedForSession = true
        wasCapturingBeforeSession = shouldResumeCapture
        return captureWasActive
    }

    mutating func resumeAfterSession() -> Bool {
        guard isPausedForSession else { return false }
        isPausedForSession = false
        let shouldResumeCapture = wasCapturingBeforeSession
        wasCapturingBeforeSession = false
        return shouldResumeCapture
    }

    mutating func pauseForOverlay(captureWasActive: Bool, shouldResumeCapture: Bool) -> Bool {
        guard !isPausedForOverlay else { return false }
        isPausedForOverlay = true
        wasCapturingBeforeOverlay = shouldResumeCapture
        return captureWasActive
    }

    mutating func resumeAfterOverlay() -> Bool {
        guard isPausedForOverlay else { return false }
        isPausedForOverlay = false
        let shouldResumeCapture = wasCapturingBeforeOverlay
        wasCapturingBeforeOverlay = false
        return shouldResumeCapture
    }

    mutating func pauseForLock(captureWasActive: Bool, shouldResumeCapture: Bool) -> Bool {
        guard !isPausedForLock else { return false }
        isPausedForLock = true
        wasCapturingBeforeLock = shouldResumeCapture
        return captureWasActive
    }

    mutating func resumeAfterLock() -> Bool {
        guard isPausedForLock else { return false }
        isPausedForLock = false
        let shouldResumeCapture = wasCapturingBeforeLock
        wasCapturingBeforeLock = false
        return shouldResumeCapture
    }
}
