import XCTest
@testable import HackMail

final class KeyedAsyncGateTests: XCTestCase {
    private actor OrderLog {
        private(set) var items: [Int] = []
        func add(_ value: Int) { items.append(value) }
    }

    func testWaitersAreServedInArrivalOrder() async throws {
        let gate = KeyedAsyncGate()
        let log = OrderLog()
        try await gate.acquire("acct")

        let first = Task { try await gate.acquire("acct"); await log.add(1); await gate.release("acct") }
        try await Task.sleep(for: .milliseconds(50))
        let second = Task { try await gate.acquire("acct"); await log.add(2); await gate.release("acct") }
        try await Task.sleep(for: .milliseconds(50))

        await gate.release("acct")
        try await first.value
        try await second.value
        let order = await log.items
        XCTAssertEqual(order, [1, 2])
    }

    func testCancelledWaiterLeavesTheQueueWithoutBlockingOthers() async throws {
        let gate = KeyedAsyncGate()
        try await gate.acquire("acct")

        let cancelled = Task { try await gate.acquire("acct") }
        try await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("A cancelled waiter should throw")
        } catch is CancellationError {}

        await gate.release("acct")
        try await gate.acquire("acct") // free again: the cancelled waiter did not keep the key held
        await gate.release("acct")
    }

    func testDifferentKeysDoNotBlockEachOther() async throws {
        let gate = KeyedAsyncGate()
        try await gate.acquire("one")
        try await gate.acquire("two")
        await gate.release("one")
        await gate.release("two")
    }
}

final class MessageStructureHintTests: XCTestCase {
    func testListLineCarriesTextPartAndAttachmentHint() throws {
        let line = #"* 4 FETCH (UID 99 FLAGS () INTERNALDATE "08-Nov-2026 20:00:00 +0000" ENVELOPE ("Sun, 8 Nov 2026 20:00:00 +0000" "Notes" (("Alex" NIL "alex" "example.test")) NIL NIL NIL NIL NIL NIL "<notes@example.test>") BODYSTRUCTURE (("TEXT" "PLAIN" ("CHARSET" "UTF-8") NIL NIL "7BIT" 10 1 NIL NIL NIL) ("APPLICATION" "OCTET-STREAM" ("NAME" "notes.md") NIL NIL "BASE64" 12 ("ATTACHMENT" ("FILENAME" "notes.md")) NIL NIL) "MIXED" ("BOUNDARY" "mixed") NIL NIL))"#
        let message = try XCTUnwrap(IMAPServerResponseParser.parseMessage(line, mailboxPath: "INBOX"))
        let hint = try XCTUnwrap(message.structure)
        XCTAssertEqual(hint.textParts.count, 1)
        XCTAssertEqual(hint.textParts.first?.section, "1")
        XCTAssertEqual(hint.textParts.first?.isHTML, false)
        XCTAssertEqual(hint.textParts.first?.charset?.lowercased(), "utf-8")
        XCTAssertEqual(hint.attachments.map(\.fileName), ["notes.md"])
        XCTAssertEqual(hint.attachments, message.attachments)
    }

    func testAttachmentOnlyMessageHasNoTextParts() throws {
        let line = #"* 5 FETCH (UID 100 FLAGS () INTERNALDATE "08-Nov-2026 20:00:00 +0000" ENVELOPE ("Sun, 8 Nov 2026 20:00:00 +0000" "Zip" (("Alex" NIL "alex" "example.test")) NIL NIL NIL NIL NIL NIL "<zip@example.test>") BODYSTRUCTURE ("APPLICATION" "ZIP" ("NAME" "files.zip") NIL NIL "BASE64" 100 NIL ("ATTACHMENT" ("FILENAME" "files.zip")) NIL NIL))"#
        let message = try XCTUnwrap(IMAPServerResponseParser.parseMessage(line, mailboxPath: "INBOX"))
        let hint = try XCTUnwrap(message.structure)
        XCTAssertTrue(hint.textParts.isEmpty)
        XCTAssertEqual(hint.attachments.map(\.fileName), ["files.zip"])
    }

    func testLineWithoutStructureHasNoHint() throws {
        let line = #"* 6 FETCH (UID 101 FLAGS () INTERNALDATE "08-Nov-2026 20:00:00 +0000" ENVELOPE ("Sun, 8 Nov 2026 20:00:00 +0000" "Plain" (("Alex" NIL "alex" "example.test")) NIL NIL NIL NIL NIL NIL "<plain@example.test>"))"#
        let message = try XCTUnwrap(IMAPServerResponseParser.parseMessage(line, mailboxPath: "INBOX"))
        XCTAssertNil(message.structure)
    }
}
