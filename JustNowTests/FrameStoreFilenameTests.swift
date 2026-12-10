import Foundation
import XCTest
@testable import JustNow

final class FrameStoreFilenameTests: XCTestCase {
    func testGeneratedPayloadNamesAreSafe() {
        let id = UUID()
        XCTAssertEqual(SafePayloadFilename.fullImage(for: id).rawValue, "\(id.uuidString).jpg")
        XCTAssertEqual(SafePayloadFilename.thumbnail(for: id).rawValue, "\(id.uuidString)_thumb.jpg")
        XCTAssertNotNil(SafePayloadFilename(rawValue: "\(id.uuidString).jpg"))
        XCTAssertNotNil(SafePayloadFilename(rawValue: "\(id.uuidString)_thumb.jpg"))
    }

    func testTraversalAndReservedNamesAreRejectedByInitAndDecoding() throws {
        let rejected = [
            "..",
            ".",
            "",
            "../secret.jpg",
            "frames/../secret.jpg",
            "frames.sqlite",
            "Frames.SQLite",
            ".store-id",
            ".store.lock",
            "manifest.json",
            "manifest.json.migrated",
            "recovery",
            "null\0byte.jpg",
        ]
        for raw in rejected {
            XCTAssertFalse(FrameStoreFilename.isSafe(raw), "Expected isSafe=false for \(raw.debugDescription)")
            XCTAssertNil(SafePayloadFilename(rawValue: raw), "Expected init?=nil for \(raw.debugDescription)")
            let json = try JSONEncoder().encode(raw)
            XCTAssertThrowsError(try JSONDecoder().decode(SafePayloadFilename.self, from: json))
        }
    }
}
