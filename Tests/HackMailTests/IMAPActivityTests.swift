import XCTest
@testable import HackMail

@MainActor
final class IMAPActivityTests: XCTestCase {
    func testBusySinceTracksOverlappingSessions() async throws {
        IMAPActivity.update(by: 1)
        IMAPActivity.update(by: 1)
        try await Task.sleep(for: .milliseconds(100))
        let since = IMAPActivity.shared.busySince
        XCTAssertNotNil(since)

        IMAPActivity.update(by: -1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(IMAPActivity.shared.busySince, since, "still busy while one session remains")

        IMAPActivity.update(by: -1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(IMAPActivity.shared.busySince)
    }

    func testExtraEndNeverGoesNegative() async throws {
        IMAPActivity.update(by: -1)
        IMAPActivity.update(by: 1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(IMAPActivity.shared.busySince)
        IMAPActivity.update(by: -1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(IMAPActivity.shared.busySince)
    }
}
