import XCTest
@testable import JustNow

final class ScreenRecordingSettingsGuideTests: XCTestCase {
    func testWindowBoundsFlipAgainstPrimaryDisplay() {
        // Quartz y grows downward from the primary display's top edge.
        XCTAssertEqual(
            ScreenRecordingSettingsGuideLayout.appKitFrame(
                fromWindowBounds: CGRect(x: 100, y: 50, width: 600, height: 400),
                primaryScreenHeight: 900
            ),
            CGRect(x: 100, y: 450, width: 600, height: 400)
        )
        // A window on a display stacked above the primary has negative Quartz y.
        XCTAssertEqual(
            ScreenRecordingSettingsGuideLayout.appKitFrame(
                fromWindowBounds: CGRect(x: -300, y: -700, width: 500, height: 300),
                primaryScreenHeight: 900
            ),
            CGRect(x: -300, y: 1300, width: 500, height: 300)
        )
    }

    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
    private let size = CGSize(width: 260, height: 130)

    func testGuideDocksOutsideTheRightEdgeBelowTheTitleBar() {
        let frame = ScreenRecordingSettingsGuideLayout.guideFrame(
            size: size,
            settingsWindow: CGRect(x: 100, y: 450, width: 600, height: 400),
            visibleFrame: screen
        )
        // 8 pt right of x 700; top 52 pt below the window's top edge at y 850.
        XCTAssertEqual(frame, CGRect(x: 708, y: 668, width: 260, height: 130))
    }

    func testGuideDocksOutsideTheLeftEdgeWhenTheRightIsFull() {
        let frame = ScreenRecordingSettingsGuideLayout.guideFrame(
            size: size,
            settingsWindow: CGRect(x: 900, y: 450, width: 500, height: 400),
            visibleFrame: screen
        )
        XCTAssertEqual(frame, CGRect(x: 632, y: 668, width: 260, height: 130))
    }

    func testGuideFallsBackOverTheSidebarWhenNeitherSideFits() {
        let frame = ScreenRecordingSettingsGuideLayout.guideFrame(
            size: size,
            settingsWindow: CGRect(x: 200, y: 450, width: 1100, height: 400),
            visibleFrame: screen
        )
        XCTAssertEqual(frame, CGRect(x: 208, y: 668, width: 260, height: 130))
    }

    func testGuideStaysOnScreenWhenSettingsHangsOffTheTop() {
        let frame = ScreenRecordingSettingsGuideLayout.guideFrame(
            size: size,
            settingsWindow: CGRect(x: 100, y: 600, width: 600, height: 400),
            visibleFrame: screen
        )
        XCTAssertEqual(frame, CGRect(x: 708, y: 737, width: 260, height: 130))
    }
}
