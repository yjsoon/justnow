import XCTest
@testable import JustNow

final class ScreenRecordingPermissionStateTests: XCTestCase {
    func testResolveLaunchStateRequestsPermissionOncePerLaunch() {
        var state = ScreenRecordingPermissionState()
        var requestCount = 0

        let first = state.resolveLaunchState(hasPermission: false) {
            requestCount += 1
            return false
        }
        let second = state.resolveLaunchState(hasPermission: false) {
            requestCount += 1
            return false
        }

        XCTAssertEqual(first, .requestedThisLaunch)
        XCTAssertEqual(second, .deniedPreviously)
        XCTAssertEqual(requestCount, 1)
    }

    func testPendingPromptResolutionRequestsRestartWhenPermissionWasGranted() {
        var state = ScreenRecordingPermissionState()

        _ = state.resolveLaunchState(hasPermission: false) { false }

        XCTAssertEqual(
            state.resolvePendingPrompt(hasPermission: true),
            .showRestartAlert
        )
        XCTAssertEqual(
            state.resolvePendingPrompt(hasPermission: true),
            .none
        )
    }

    func testPendingPromptResolutionWaitsForAppDeactivationBeforeShowingPermissionAlert() {
        var state = ScreenRecordingPermissionState()

        _ = state.resolveLaunchState(hasPermission: false) { false }

        XCTAssertEqual(
            state.resolvePendingPrompt(hasPermission: false),
            .none
        )

        state.noteApplicationDidResignActive()

        XCTAssertEqual(
            state.resolvePendingPrompt(hasPermission: false),
            .showPermissionAlert
        )
    }

    func testNativePromptWithoutDeactivationStillResolvesOnReturn() {
        // A menu bar app may never become active before macOS's prompt sends
        // the user to System Settings; returning must still offer guidance.
        var state = ScreenRecordingPermissionState()
        _ = state.resolveLaunchState(hasPermission: false) { false }

        state.noteShowedNativePrompt()

        XCTAssertTrue(state.mayHaveGrantedThisLaunch)
        XCTAssertEqual(state.resolvePendingPrompt(hasPermission: false), .showPermissionAlert)
    }

    func testReturningFromSettingsWithoutVisibleGrantOffersRelaunch() {
        // A live grant leaves preflight false in this process, so returning
        // from System Settings must offer a relaunch rather than rely on it.
        var state = ScreenRecordingPermissionState()
        XCTAssertFalse(state.mayHaveGrantedThisLaunch)

        state.noteOpenedPermissionSettings()
        XCTAssertEqual(state.resolvePendingPrompt(hasPermission: false), .none)
        XCTAssertFalse(state.mayHaveGrantedThisLaunch)

        state.noteApplicationDidResignActive()
        XCTAssertEqual(state.resolvePendingPrompt(hasPermission: false), .showPermissionAlert)
        XCTAssertTrue(state.mayHaveGrantedThisLaunch)
        XCTAssertEqual(state.resolvePendingPrompt(hasPermission: false), .none)
    }

    func testPermissionAlertPresentationCanBeForced() {
        var state = ScreenRecordingPermissionState()

        XCTAssertTrue(state.consumePermissionAlertPresentation())
        XCTAssertFalse(state.consumePermissionAlertPresentation())
        XCTAssertTrue(state.consumePermissionAlertPresentation(force: true))
    }

    func testRestartAlertPresentationOnlyShowsOnce() {
        var state = ScreenRecordingPermissionState()

        XCTAssertTrue(state.consumeRestartAlertPresentation())
        XCTAssertFalse(state.consumeRestartAlertPresentation())
    }
}
