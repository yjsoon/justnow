import Foundation

/// Exhaustive capture lifecycle status surfaced in the menu bar status row and
/// used to derive the status-item glyph and updater startup gate.
nonisolated enum CaptureStatus: Equatable, Sendable, CaseIterable {
    case active
    case starting
    case resuming
    case restarting
    case awaitingPermission
    case noPermission
    case restartRequired
    case sleeping
    case screenOff
    case recovering
    case error
    case failed
    case stopped
    case captureHelpNeeded
    case screenLocked
    case sessionInactive
    case pausedForOverlay
    case pausedByUser

    var displayText: String {
        switch self {
        case .active: "Active"
        case .starting: "Starting..."
        case .resuming: "Resuming..."
        case .restarting: "Restarting..."
        case .awaitingPermission: "Awaiting Permission"
        case .noPermission: "No Permission"
        case .restartRequired: "Restart Required"
        case .sleeping: "Sleeping..."
        case .screenOff: "Screen Off"
        case .recovering: "Recovering…"
        case .error: "Error"
        case .failed: "Failed"
        case .stopped: "Stopped"
        case .captureHelpNeeded: "Capture Help Needed"
        case .screenLocked: "Screen Locked"
        case .sessionInactive: "Session Inactive"
        case .pausedForOverlay: "Paused (Overlay)"
        case .pausedByUser: "Paused (User)"
        }
    }

    /// Transitional states are about to record; permission states surface
    /// through their own alert and help menu item. Every other status means
    /// capture is parked, so it shows the system-pause glyph unless manual
    /// pause is active.
    var defaultStatusItemState: StatusItemCaptureState {
        switch self {
        case .active, .starting, .resuming, .restarting,
             .awaitingPermission, .noPermission, .restartRequired:
            .recording
        case .sleeping, .screenOff, .recovering, .error, .failed, .stopped,
             .captureHelpNeeded, .screenLocked, .sessionInactive,
             .pausedForOverlay, .pausedByUser:
            .pausedForSystemReason
        }
    }

    /// True when capture is not starting soon, so Sparkle updates should not
    /// stay deferred waiting for a live capture start.
    var shouldStartUpdaterIfNeeded: Bool {
        switch self {
        case .recovering, .captureHelpNeeded, .error:
            true
        case .active, .starting, .resuming, .restarting, .awaitingPermission,
             .noPermission, .restartRequired, .sleeping, .screenOff, .failed,
             .stopped, .screenLocked, .sessionInactive, .pausedForOverlay,
             .pausedByUser:
            false
        }
    }
}

/// Lifecycle blockers ordered by precedence (`userPaused` > `overlay` >
/// `sessionInactive` > `screenLocked`), pairing each blocker with its menu
/// status and history session end reason.
nonisolated enum CaptureBlockReason: Equatable, Sendable {
    case userPaused
    case overlay
    case sessionInactive
    case screenLocked

    var status: CaptureStatus {
        switch self {
        case .userPaused: .pausedByUser
        case .overlay: .pausedForOverlay
        case .sessionInactive: .sessionInactive
        case .screenLocked: .screenLocked
        }
    }

    var sessionEndReason: CaptureSessionEndReason {
        switch self {
        case .userPaused: .paused
        case .overlay: .overlay
        case .sessionInactive: .sessionInactive
        case .screenLocked: .screenLock
        }
    }
}

/// Menu bar icon state derived from the capture status funnel. Manual pause
/// wins over everything; a lifecycle block or any non-recording status flips
/// the glyph so a silently non-recording app is visible at a glance.
nonisolated enum StatusItemCaptureState: Equatable, Sendable {
    case recording
    case pausedManually
    case pausedForSystemReason

    static func resolve(
        status: CaptureStatus,
        isUserPaused: Bool,
        blockReason: CaptureBlockReason?
    ) -> StatusItemCaptureState {
        if isUserPaused {
            return .pausedManually
        }
        // Any remaining blocker is a system/lifecycle reason.
        if blockReason != nil {
            return .pausedForSystemReason
        }
        return status.defaultStatusItemState
    }
}
