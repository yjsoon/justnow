import XCTest
@testable import JustNow

final class AgentStatusPublisherTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentStatusPublisherTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    func testRecordingIsOnOnlyWhileCaptureIsRunningOrStarting() {
        var tokens = Set<String>()
        for status in CaptureStatus.allCases {
            XCTAssertTrue(tokens.insert(status.agentStatusToken).inserted)
            switch status {
            case .active, .starting, .resuming, .restarting:
                XCTAssertTrue(status.agentRecordingOn)
            default:
                XCTAssertFalse(status.agentRecordingOn)
            }
        }
    }

    func testSnapshotCarriesStatusWithoutHistoryContent() throws {
        let publishedAt = Date(timeIntervalSince1970: 1_765_000_000)
        let snapshot = AgentStatusSnapshot.make(
            captureStatus: .pausedByUser,
            hasScreenRecordingPermission: true,
            updatedAt: publishedAt,
            appVersion: "1.5.10",
            appBuild: "42"
        )
        let object = try JSONSerialization.jsonObject(with: snapshot.jsonData()) as? [String: Any]

        XCTAssertEqual(
            Set(object?.keys.map { $0 } ?? []),
            [
                "version", "updatedAt", "captureStatus", "recording",
                "screenRecordingPermission", "appVersion", "appBuild",
            ]
        )
        XCTAssertEqual((object?["version"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual(object?["captureStatus"] as? String, "pausedByUser")
        XCTAssertEqual(object?["recording"] as? String, "off")
        XCTAssertEqual(object?["screenRecordingPermission"] as? String, "granted")
        XCTAssertEqual(object?["updatedAt"] as? String, "2025-12-06T05:46:40Z")
        XCTAssertEqual(object?["appVersion"] as? String, "1.5.10")
        XCTAssertEqual(object?["appBuild"] as? String, "42")
    }

    func testPublishWritesOwnerOnlySnapshotAndLeavesASymlinkUntouched() throws {
        let publishedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let publisher = AgentStatusPublisher(
            directory: directory,
            appVersion: "9.9.9",
            appBuild: "1",
            now: { publishedAt }
        )

        publisher.publish(captureStatus: .active, hasScreenRecordingPermission: false)
        publisher.flushForTesting()

        let statusURL = directory.appendingPathComponent(AgentStatusSnapshot.filename)
        let attributes = try FileManager.default.attributesOfItem(atPath: statusURL.path)
        let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(permissions.intValue, 0o600)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        let directoryPermissions = try XCTUnwrap(directoryAttributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(directoryPermissions.intValue, 0o700)

        let object = try JSONSerialization.jsonObject(
            with: Data(contentsOf: statusURL)
        ) as? [String: Any]
        XCTAssertEqual(object?["recording"] as? String, "on")
        XCTAssertEqual(object?["screenRecordingPermission"] as? String, "notGranted")
        XCTAssertEqual(object?["captureStatus"] as? String, "active")

        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentStatusPublisherTarget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outside) }
        let marker = Data("do-not-follow".utf8)
        try marker.write(to: outside)
        try FileManager.default.removeItem(at: statusURL)
        try FileManager.default.createSymbolicLink(at: statusURL, withDestinationURL: outside)

        publisher.publish(captureStatus: .stopped, hasScreenRecordingPermission: true)
        publisher.flushForTesting()

        XCTAssertEqual(try Data(contentsOf: outside), marker)
        XCTAssertTrue(FrameStoreFile.isSymbolicLink(at: statusURL))
    }
}
