import AppKit
import XCTest
@testable import JustNow

@MainActor
final class StatusItemControllerTests: XCTestCase {
    private var controllers: [StatusItemController] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() {
        controllers.removeAll()
        super.tearDown()
    }

    func testSetPausedUpdatesPauseMenuItemTitle() throws {
        let controller = makeController()

        controller.setPaused(true)

        XCTAssertEqual(
            try XCTUnwrap(controller.item(for: .pauseToggle)).title,
            "Resume Recording"
        )

        controller.setPaused(false)

        XCTAssertEqual(
            try XCTUnwrap(controller.item(for: .pauseToggle)).title,
            "Pause Recording"
        )
    }

    func testSetFrameCountCaptureStatusAndPermissionHelpUpdateMenuItems() throws {
        let controller = makeController()

        controller.setFrameCount(42)
        controller.setCaptureStatus(.active)
        controller.setPermissionHelpVisible(true)
        XCTAssertTrue(try XCTUnwrap(controller.item(for: .relaunchForPermission)).isHidden)
        controller.setRelaunchVisible(true)

        XCTAssertEqual(
            try XCTUnwrap(controller.item(for: .frameCount)).title,
            "Frames: 42"
        )
        XCTAssertEqual(
            try XCTUnwrap(controller.item(for: .captureStatus)).title,
            "Capture: Active"
        )
        XCTAssertFalse(try XCTUnwrap(controller.item(for: .permissionHelp)).isHidden)
        XCTAssertFalse(try XCTUnwrap(controller.item(for: .relaunchForPermission)).isHidden)
    }

    func testMenuWillOpenInvokesRefreshCallback() {
        var callbackCount = 0
        let controller = makeController(menuWillOpen: {
            callbackCount += 1
        })

        controller.menuWillOpen(NSMenu())

        XCTAssertEqual(callbackCount, 1)
    }

    func testSetCaptureStateDrivesButtonGlyph() {
        let controller = makeController()

        controller.setCaptureState(.recording)
        XCTAssertEqual(controller.statusItemButtonDescriptionForTesting, "JustNow")

        controller.setCaptureState(.pausedManually)
        XCTAssertEqual(controller.statusItemButtonDescriptionForTesting, "JustNow (Paused)")

        controller.setCaptureState(.pausedForSystemReason)
        XCTAssertEqual(controller.statusItemButtonDescriptionForTesting, "JustNow (Not Recording)")
    }

    func testSetPausedOnlyUpdatesMenuRowNotButtonGlyph() {
        let controller = makeController()

        controller.setCaptureState(.recording)
        controller.setPaused(true)

        XCTAssertEqual(controller.statusItemButtonDescriptionForTesting, "JustNow")
        XCTAssertEqual(
            controller.item(for: .pauseToggle)?.title,
            "Resume Recording"
        )
    }

    func testWatchOnlyMenuHasNoRewindRows() throws {
        let controller = makeController(mode: .watch)

        for tag in [StatusMenuItemTag.showTimeline, .pauseToggle, .frameCount, .captureStatus, .permissionHelp] {
            XCTAssertNil(controller.item(for: tag))
        }
        XCTAssertEqual(try XCTUnwrap(controller.item(for: .watchStatus)).title, "Watch: Active")
    }

    func testRewindOnlyMenuHasNoWatchRows() {
        let controller = makeController(mode: .rewind)

        XCTAssertNil(controller.item(for: .watchStatus))
        XCTAssertNil(controller.item(for: .accessibilityHelp))
        XCTAssertNotNil(controller.item(for: .showTimeline))
    }

    func testWatchStatusDrivesRowHelpItemAndGlyphTogether() throws {
        let controller = makeController(mode: .watch)

        controller.setWatchStatus(.needsAccessibility)
        XCTAssertEqual(try XCTUnwrap(controller.item(for: .watchStatus)).title, "Watch: Needs Accessibility")
        XCTAssertFalse(try XCTUnwrap(controller.item(for: .accessibilityHelp)).isHidden)
        XCTAssertEqual(controller.statusItemButtonDescriptionForTesting, "JustNow (Watch Needs Accessibility)")

        controller.setWatchStatus(.active)
        XCTAssertTrue(try XCTUnwrap(controller.item(for: .accessibilityHelp)).isHidden)
        XCTAssertEqual(controller.statusItemButtonDescriptionForTesting, "JustNow (Watching)")
    }

    func testBothModeGlyphReportsCaptureAndWatchState() {
        let controller = makeController(mode: .both)

        controller.setCaptureState(.pausedManually)
        controller.setWatchStatus(.needsAccessibility)
        XCTAssertEqual(
            controller.statusItemButtonDescriptionForTesting,
            "JustNow (Paused), Watch Needs Accessibility"
        )

        controller.setCaptureState(.recording)
        controller.setWatchStatus(.active)
        XCTAssertEqual(controller.statusItemButtonDescriptionForTesting, "JustNow, Watching")
        XCTAssertNotNil(controller.item(for: .captureStatus))
        XCTAssertNotNil(controller.item(for: .watchStatus))
    }

    private func makeController(
        mode: AppMode = .rewind,
        menuWillOpen: @escaping () -> Void = {}
    ) -> StatusItemController {
        let controller = StatusItemController(
            actions: StatusItemControllerActions(
                showTimeline: {},
                toggleCapturePause: {},
                showSettings: {},
                checkForUpdates: {},
                quitApp: {},
                showScreenRecordingHelp: {},
                relaunch: {},
                showAccessibilitySettings: {},
                menuWillOpen: menuWillOpen
            ),
            mode: mode
        )
        controllers.append(controller)
        return controller
    }
}
