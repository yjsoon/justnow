import Foundation
import XCTest
@testable import JustNow

final class AgentStatusFileTests: XCTestCase {
    func testWritesStatusWithoutHistoryContentInAnOwnerOnlyDirectory() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentStatusFileTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let cases: [(CaptureStatus, String, Bool)] = [
            (.active, "active", true),
            (.starting, "starting", true),
            (.resuming, "resuming", true),
            (.restarting, "restarting", true),
            (.noPermission, "noPermission", false),
            (.pausedByUser, "pausedByUser", false),
        ]
        for (status, name, recording) in cases {
            try AgentStatusFile.write(status, hasScreenRecordingPermission: recording, in: directory)

            let data = try Data(contentsOf: directory.appendingPathComponent(AgentStatusFile.filename))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(
                Set(object.keys),
                [
                    "processIdentifier", "captureStatus", "recording", "screenRecordingPermission",
                    "updatedAt", "appVersion", "appBuild",
                ]
            )
            XCTAssertEqual(object["processIdentifier"] as? Int, Int(ProcessInfo.processInfo.processIdentifier))
            XCTAssertEqual(object["captureStatus"] as? String, name)
            XCTAssertEqual(object["recording"] as? Bool, recording, name)
            XCTAssertEqual(object["screenRecordingPermission"] as? Bool, recording, name)
        }

        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }
}
