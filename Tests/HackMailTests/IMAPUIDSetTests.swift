import XCTest
@testable import HackMail

final class IMAPUIDSetTests: XCTestCase {
    func testCollapsesConsecutiveRuns() {
        XCTAssertEqual(IMAPUIDSet.make([101, 102, 103, 110, 112, 113]), "101:103,110,112:113")
    }

    func testSortsDeduplicatesAndDropsInvalidUIDs() {
        XCTAssertEqual(IMAPUIDSet.make([5, 3, 4, 4, 0, -2]), "3:5")
        XCTAssertEqual(IMAPUIDSet.make([7]), "7")
    }

    func testEmptyInputHasNoSet() {
        XCTAssertNil(IMAPUIDSet.make([]))
        XCTAssertNil(IMAPUIDSet.make([0, -1]))
    }

    func testLargeContiguousSelectionStaysShort() {
        XCTAssertEqual(IMAPUIDSet.make(Array(1000...3000)), "1000:3000")
    }
}
