import Foundation
import XCTest
@testable import JustNow

final class AgentStatusFileTests: XCTestCase {
    func testWritesStatusWithoutHistoryContentInAnOwnerOnlyDirectory() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentStatusFileTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        try AgentStatusFile.write(.active, hasScreenRecordingPermission: true, in: directory)
        try AgentStatusFile.write(.pausedByUser, hasScreenRecordingPermission: false, in: directory)

        let data = try Data(contentsOf: directory.appendingPathComponent(AgentStatusFile.filename))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(
            Set(object.keys),
            ["captureStatus", "recording", "screenRecordingPermission", "updatedAt"]
        )
        XCTAssertEqual(object["captureStatus"] as? String, "pausedByUser")
        XCTAssertEqual(object["recording"] as? Bool, false)
        XCTAssertEqual(object["screenRecordingPermission"] as? Bool, false)

        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }
}
