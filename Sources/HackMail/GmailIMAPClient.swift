import Foundation
import CoreFoundation
import Network
import os

struct GmailIMAPClient {
    static let maximumAttachmentDownloadBytes = 50 * 1024 * 1024

    func fetchMailbox(
        email: String,
        password: String,
        path: String,
        limit: Int = 30,
        progress: (@Sendable (MailboxLoadProgress) -> Void)? = nil
    ) async throws -> MailboxSnapshot {
        try await withSession(email: email, password: password, progress: progress) { session in
            let mailboxes = try await session.fetchMailboxes()
            let messages = try await session.fetchMailbox(path: path, limit: limit)
            return MailboxSnapshot(mailboxes: mailboxes, messages: messages)
        }
    }

    func searchMailbox(
        email: String,
        password: String,
        path: String,
        query: String,
        limit: Int = 30,
        progress: (@Sendable (MailboxLoadProgress) -> Void)? = nil
    ) async throws -> MailboxSearchSnapshot {
        guard !query.isEmpty, query.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw IMAPError.invalidSearchQuery
        }
        return try await withSession(email: email, password: password, progress: progress) { session in
            let matchingUIDs = try await session.searchMailbox(path: path, query: query)
            await session.report(.searchFetchingHeaders)
            let firstPage = Array(matchingUIDs.prefix(max(1, limit)))
            let messages = try await session.fetchMessages(uids: firstPage, mailboxPath: path)
            return MailboxSearchSnapshot(matchingUIDs: matchingUIDs, messages: messages)
        }
    }

    func fetchMessages(uids: [Int], mailboxPath: String, email: String, password: String) async throws -> [MailMessage] {
        guard !uids.isEmpty else { return [] }
        return try await withSession(email: email, password: password) { session in
            try await session.fetchMessages(uids: uids, mailboxPath: mailboxPath)
        }
    }

    func waitForInboxChange(
        email: String,
        password: String,
        knownMessageCount: Int?,
        knownLatestUID: Int?,
        timeout: Duration = .seconds(1_500)
    ) async throws -> InboxIdleUpdate {
        try await withSession(email: email, password: password) { session in
            let currentCount = try await session.selectMailboxAndGetMessageCount(path: "INBOX")
            let unreadCount = try await session.unseenMessageCount()
            let currentUIDs = try await session.searchUIDs(after: knownLatestUID)
            if let knownLatestUID, !currentUIDs.isEmpty {
                let headers = try await session.fetchMessages(uids: Array(currentUIDs.suffix(5)), mailboxPath: "INBOX")
                return InboxIdleUpdate(
                    messageCount: currentCount,
                    unreadCount: unreadCount,
                    hasNewMessages: true,
                    hasMailboxChange: true,
                    newestUID: currentUIDs.max() ?? knownLatestUID,
                    newMessageCount: currentUIDs.count,
                    newSubjects: headers.map(\.subject)
                )
            }
            if knownLatestUID != nil, currentUIDs.isEmpty,
               let knownMessageCount, currentCount > knownMessageCount {
                let allUIDs = try await session.searchUIDs(after: nil)
                let count = max(1, currentCount - knownMessageCount)
                let fallbackUIDs = Array(allUIDs.suffix(min(count, 5)))
                let headers = try await session.fetchMessages(uids: fallbackUIDs, mailboxPath: "INBOX")
                return InboxIdleUpdate(
                    messageCount: currentCount,
                    unreadCount: unreadCount,
                    hasNewMessages: true,
                    hasMailboxChange: true,
                    newestUID: allUIDs.max(),
                    newMessageCount: count,
                    newSubjects: headers.map(\.subject)
                )
            }
            let startingUID = knownLatestUID ?? currentUIDs.max()
            let idleUpdate = try await session.waitForInboxExists(after: currentCount, timeout: timeout)
            var newUIDs = try await session.searchUIDs(after: startingUID)
            var newMessageCount = newUIDs.count
            var newestUID = newUIDs.max() ?? startingUID
            if newUIDs.isEmpty, idleUpdate.sawNewMessage {
                let allUIDs = try await session.searchUIDs(after: nil)
                newMessageCount = max(1, idleUpdate.messageCount - currentCount)
                newUIDs = Array(allUIDs.suffix(min(newMessageCount, 5)))
                newestUID = allUIDs.max() ?? startingUID
            }
            let headers = try await session.fetchMessages(uids: Array(newUIDs.suffix(5)), mailboxPath: "INBOX")
            let latestUnreadCount = try await session.unseenMessageCount()
            return InboxIdleUpdate(
                messageCount: idleUpdate.messageCount,
                unreadCount: latestUnreadCount,
                hasNewMessages: idleUpdate.sawNewMessage || !newUIDs.isEmpty,
                hasMailboxChange: idleUpdate.hasMailboxChange || !newUIDs.isEmpty,
                newestUID: newestUID,
                newMessageCount: newMessageCount,
                newSubjects: headers.map(\.subject)
            )
        }
    }

    func fetchInboxMonitorState(email: String, password: String) async throws -> InboxMonitorState {
        try await withSession(email: email, password: password) { session in
            let messageCount = try await session.selectMailboxAndGetMessageCount(path: "INBOX")
            let unreadCount = try await session.unseenMessageCount()
            let latestUID = try await session.searchUIDs(after: nil).max()
            return InboxMonitorState(messageCount: messageCount, unreadCount: unreadCount, latestUID: latestUID)
        }
    }

    func fetchBody(
        uid: Int,
        mailboxPath: String,
        email: String,
        password: String,
        full: Bool = false,
        preferHTML: Bool = true,
        structure: MessageStructureHint? = nil,
        progress: (@Sendable (MailboxLoadProgress) -> Void)? = nil
    ) async throws -> FetchedMessageBody {
        // Reads share one logged-in connection per account, so a click on a message skips connect and login.
        try await IMAPReaderPool.shared.run(email: email, password: password, lane: .read, progress: progress, purpose: "readMessage") { session in
            try await session.fetchBody(mailboxPath: mailboxPath, uid: uid, full: full, preferHTML: preferHTML, hint: structure)
        }
    }

    /// Closes the shared connections (for example before the Mac sleeps, or when an account is removed).
    static func closeReaderConnections() async {
        await IMAPReaderPool.shared.closeAll()
    }

    /// Aborts whatever message read is in flight by closing the read connection (the Cancel button). Moving on to
    /// another message does not use this: it lets the in-flight request finish so the connection stays warm.
    static func abortMessageReads() async {
        await IMAPReaderPool.shared.closeAll(lane: .read)
    }

    func fetchAttachment(
        uid: Int,
        mailboxPath: String,
        attachment: MailAttachmentInfo,
        email: String,
        password: String
    ) async throws -> Data {
        guard attachment.encodedSize <= Self.maximumAttachmentDownloadBytes else {
            throw IMAPError.attachmentTooLarge
        }
        return try await withSession(email: email, password: password) { session in
            try await session.selectMailbox(path: mailboxPath)
            return try await session.fetchAttachment(
                uid: uid,
                section: attachment.section,
                transferEncoding: attachment.transferEncoding,
                maximumBytes: Self.maximumAttachmentDownloadBytes
            )
        }
    }

    /// Fetches a message's attachments in one session so they can be attached to a forward. Called only from
    /// an explicit Forward. Attachments that exceed the per-attachment limit, or that would push the total
    /// past `remainingBytes`, are skipped (by name) instead of failing the whole forward.
    func fetchAttachmentsForForward(
        uid: Int,
        mailboxPath: String,
        attachments: [MailAttachmentInfo],
        remainingBytes: Int,
        email: String,
        password: String,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> ForwardedAttachments {
        guard !attachments.isEmpty else { return ForwardedAttachments(attachments: [], skipped: []) }
        return try await withSession(email: email, password: password) { session in
            try await session.selectMailbox(path: mailboxPath)
            var remaining = remainingBytes
            var fetched: [MailAttachment] = []
            var skipped: [String] = []
            for (index, info) in attachments.enumerated() {
                try Task.checkCancellation()
                // Base64 inflates by ~4/3, so the decoded size is about 3/4 of the encoded size.
                guard info.encodedSize <= Self.maximumAttachmentDownloadBytes, info.encodedSize / 4 * 3 <= remaining else {
                    skipped.append(info.fileName)
                    continue
                }
                progress?("Fetching attachment \(index + 1) of \(attachments.count)…")
                do {
                    let data = try await session.fetchAttachment(
                        uid: uid,
                        section: info.section,
                        transferEncoding: info.transferEncoding,
                        maximumBytes: min(remaining, Self.maximumAttachmentDownloadBytes)
                    )
                    remaining -= data.count
                    fetched.append(MailAttachment(
                        fileName: info.fileName,
                        mimeType: info.mimeType.isEmpty ? "application/octet-stream" : info.mimeType,
                        data: data
                    ))
                } catch IMAPError.attachmentTooLarge {
                    skipped.append(info.fileName)
                }
            }
            return ForwardedAttachments(attachments: fetched, skipped: skipped)
        }
    }

    func archive(uid: Int, mailboxPath: String, email: String, password: String, label: String = "Archiving the message…", progress: (@Sendable (MailboxLoadProgress) -> Void)? = nil) async throws {
        try await archive(uids: [uid], mailboxPath: mailboxPath, email: email, password: password, label: label, progress: progress)
    }

    func setStarred(uid: Int, mailboxPath: String, starred: Bool, email: String, password: String) async throws {
        try await withSession(email: email, password: password, shouldLogout: false) { session in
            try await session.selectMailbox(path: mailboxPath)
            try await session.setStarred(uid: uid, starred: starred)
        }
    }

    /// Marks a message read and, for the Inbox, returns the server's new unread count, in one round trip on the
    /// background connection (so it never delays the message text the user is waiting for). Idempotent.
    func markAsReadAndFetchUnreadCount(uid: Int, mailboxPath: String, email: String, password: String) async throws -> Int? {
        let countsInbox = mailboxPath.caseInsensitiveCompare("INBOX") == .orderedSame
        return try await IMAPReaderPool.shared.run(email: email, password: password, lane: .background, progress: nil, purpose: "markAsRead") { session in
            try await session.markAsRead(mailboxPath: mailboxPath, uid: uid, countUnread: countsInbox)
        }
    }

    func setStarred(uids: [Int], mailboxPath: String, starred: Bool, email: String, password: String) async throws {
        guard !uids.isEmpty else { return }
        try await withSession(email: email, password: password, shouldLogout: false) { session in
            try await session.selectMailbox(path: mailboxPath)
            try await session.setStarred(uids: uids, starred: starred)
        }
    }

    func move(uid: Int, from mailboxPath: String, to destination: String, email: String, password: String, label: String = "Moving the message…", progress: (@Sendable (MailboxLoadProgress) -> Void)? = nil) async throws {
        try await move(uids: [uid], from: mailboxPath, to: destination, email: email, password: password, label: label, progress: progress)
    }

    func move(uids: [Int], from mailboxPath: String, to destination: String, email: String, password: String, label: String = "Moving messages…", progress: (@Sendable (MailboxLoadProgress) -> Void)? = nil) async throws {
        guard !uids.isEmpty else { return }
        try await withSession(email: email, password: password, progress: progress) { session in
            await session.report(.actionOpeningFolder)
            try await session.selectMailbox(path: mailboxPath)
            await session.report(.actionApplying(label))
            try await session.move(uids: uids, to: destination)
            await session.report(.actionConfirming)
        }
    }

    func delete(uid: Int, mailboxPath: String, isTrash: Bool, trashPath: String?, email: String, password: String, label: String = "Deleting the message…", progress: (@Sendable (MailboxLoadProgress) -> Void)? = nil) async throws {
        try await delete(uids: [uid], mailboxPath: mailboxPath, isTrash: isTrash, trashPath: trashPath, email: email, password: password, label: label, progress: progress)
    }

    func delete(uids: [Int], mailboxPath: String, isTrash: Bool, trashPath: String?, email: String, password: String, label: String = "Deleting messages…", progress: (@Sendable (MailboxLoadProgress) -> Void)? = nil) async throws {
        guard !uids.isEmpty else { return }
        try await withSession(email: email, password: password, progress: progress) { session in
            await session.report(.actionOpeningFolder)
            try await session.selectMailbox(path: mailboxPath)
            await session.report(.actionApplying(label))
            if isTrash {
                try await session.permanentlyDelete(uids: uids)
            } else if let trashPath {
                try await session.move(uids: uids, to: trashPath)
            } else {
                throw IMAPError.protocolError("Gmail did not provide a Trash mailbox.")
            }
            await session.report(.actionConfirming)
        }
    }

    func archive(uids: [Int], mailboxPath: String, email: String, password: String, label: String = "Archiving messages…", progress: (@Sendable (MailboxLoadProgress) -> Void)? = nil) async throws {
        guard !uids.isEmpty else { return }
        try await withSession(email: email, password: password, progress: progress) { session in
            await session.report(.actionOpeningFolder)
            try await session.selectMailbox(path: mailboxPath)
            await session.report(.actionApplying(label))
            try await session.archive(uids: uids)
            await session.report(.actionConfirming)
        }
    }

    private func withSession<T: Sendable>(
        email: String,
        password: String,
        shouldLogout: Bool = true,
        progress: (@Sendable (MailboxLoadProgress) -> Void)? = nil,
        purpose: String = #function,
        operation: @Sendable (IMAPSession) async throws -> T
    ) async throws -> T {
        let session = IMAPSession(purpose: purpose)
        await session.setProgress(progress)
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await session.open(email: email, password: password)
                let result = try await operation(session)
                try Task.checkCancellation()
                if shouldLogout {
                    await session.report(.signingOut)
                    await session.logout()
                }
                await session.close()
                return result
            } catch {
                await session.close()
                throw error
            }
        } onCancel: {
            Task { await session.close() }
        }
    }
}

/// Prepares a user-typed Gmail search for `X-GM-RAW`. The gmail.com search box accepts a space after an
/// operator's colon (`to: tim subject: blade`), but IMAP expects the compact form (`to:tim subject:blade`).
enum GmailSearchQuery {
    private static let operators = [
        "from", "to", "cc", "bcc", "subject", "label", "in", "is", "has", "filename", "before", "after",
        "older", "newer", "older_than", "newer_than", "larger", "smaller", "size", "category", "deliveredto",
        "list", "rfc822msgid", "id"
    ].joined(separator: "|")

    // An operator, its colon, then spaces before a value. The lookahead leaves `to: subject:x` alone, where
    // the next word is another operator and the first has no value.
    private static let spacedOperator = try! NSRegularExpression(
        pattern: "(?<![\\w])(-?(?:\(operators)):)[ \\t]+(?=\\S)(?!(?:\(operators)):)",
        options: [.caseInsensitive]
    )

    static func normalized(_ query: String) -> String {
        let range = NSRange(query.startIndex..., in: query)
        return spacedOperator.stringByReplacingMatches(in: query, range: range, withTemplate: "$1")
    }
}

/// Builds an IMAP sequence set from UIDs, collapsing consecutive runs (`101,102,103,110` -> `101:103,110`)
/// so a large selection does not produce a very long command line.
enum IMAPUIDSet {
    static func make(_ uids: [Int]) -> String? {
        let unique = Array(Set(uids.filter { $0 > 0 })).sorted()
        guard var runStart = unique.first else { return nil }
        var previous = runStart
        var parts: [String] = []
        func close() { parts.append(runStart == previous ? "\(runStart)" : "\(runStart):\(previous)") }
        for uid in unique.dropFirst() {
            if uid == previous + 1 { previous = uid; continue }
            close()
            runStart = uid
            previous = uid
        }
        close()
        return parts.joined(separator: ",")
    }
}

enum IMAPCommandText {
    /// Wraps `value` in an IMAP quoted string. Rejects CR, LF, NUL and other control characters, which
    /// would otherwise end the command early and let a value inject its own IMAP commands.
    static func quote(_ value: String) throws -> String {
        guard value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw IMAPError.invalidCommandText
        }
        return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// First-in-first-out mutual exclusion per key, for async work that must not interleave (one command stream per
/// connection). A waiting caller that is cancelled leaves the queue.
actor KeyedAsyncGate {
    private var held = Set<String>()
    private var waiters: [String: [(id: UUID, continuation: CheckedContinuation<Void, Error>)]] = [:]

    func acquire(_ key: String) async throws {
        if !held.contains(key) {
            held.insert(key)
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiters[key, default: []].append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(key: key, id: id) }
        }
    }

    /// Hands the key to the next waiter, or frees it.
    func release(_ key: String) {
        if var queue = waiters[key], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[key] = queue.isEmpty ? nil : queue
            next.continuation.resume()
        } else {
            held.remove(key)
        }
    }

    private func cancelWaiter(key: String, id: UUID) {
        guard var queue = waiters[key], let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let waiter = queue.remove(at: index)
        waiters[key] = queue.isEmpty ? nil : queue
        waiter.continuation.resume(throwing: CancellationError())
    }
}

/// Separate connections per account so background housekeeping (mark as read, unread count) can never queue ahead
/// of the message text the user is waiting for.
private enum IMAPPoolLane: String {
    case read
    case background
}

/// One logged-in IMAP connection per account and lane, reused for message reads so a click skips connect, LOGIN and
/// LOGOUT. Operations on an account run one at a time. Credentials are passed in per call and never stored here.
/// A connection that fails is discarded; if a reused connection turns out to be dead, the operation is retried
/// once on a fresh one (reads and \Seen are idempotent). Idle connections are closed after ten minutes, and all
/// are closed when the Mac sleeps.
private actor IMAPReaderPool {
    static let shared = IMAPReaderPool()
    private static let idleLifetime: Duration = .seconds(600)

    private let gate = KeyedAsyncGate()
    private var sessions: [String: IMAPSession] = [:]
    private var idleGeneration: [String: Int] = [:]

    func run<T: Sendable>(
        email: String,
        password: String,
        lane: IMAPPoolLane,
        progress: (@Sendable (MailboxLoadProgress) -> Void)?,
        purpose: String,
        operation: @Sendable (IMAPSession) async throws -> T
    ) async throws -> T {
        let key = "\(email.lowercased())|\(lane.rawValue)"
        try await gate.acquire(key)
        idleGeneration[key, default: 0] += 1 // an idle expiry that was pending no longer applies
        do {
            try Task.checkCancellation()
            let result = try await perform(key: key, email: email, password: password, progress: progress, purpose: purpose, operation: operation)
            await gate.release(key)
            scheduleIdleExpiry(key)
            return result
        } catch {
            await gate.release(key)
            if sessions[key] != nil { scheduleIdleExpiry(key) }
            throw error
        }
    }

    private func perform<T: Sendable>(
        key: String,
        email: String,
        password: String,
        progress: (@Sendable (MailboxLoadProgress) -> Void)?,
        purpose: String,
        operation: @Sendable (IMAPSession) async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            attempt += 1
            var reusable: IMAPSession?
            if let existing = sessions[key] {
                if await existing.isOpen { reusable = existing } else { sessions[key] = nil }
            }
            let reused = reusable != nil
            let session = reusable ?? IMAPSession(purpose: purpose)
            await session.setProgress(progress)
            let generation = await session.beginWork()
            do {
                let result: T = try await withTaskCancellationHandler {
                    if !reused {
                        try await session.open(email: email, password: password)
                        sessions[key] = session
                    }
                    return try await operation(session)
                } onCancel: {
                    // Moving on to another message cancels this read, but its connection is the warm one the next
                    // read needs: let the request finish. Only abandon it if it is still stuck after a while.
                    Task {
                        try? await Task.sleep(for: .seconds(10))
                        await session.closeIfStillWorking(generation)
                    }
                }
                await session.endWork()
                return result
            } catch {
                await session.endWork()
                sessions[key] = nil
                await session.close()
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                if reused, attempt == 1, Self.isDeadConnection(error) { continue }
                throw error
            }
        }
    }

    private static func isDeadConnection(_ error: Error) -> Bool {
        switch error {
        case IMAPError.connection, IMAPError.timeout: true
        default: false
        }
    }

    private func scheduleIdleExpiry(_ key: String) {
        let generation = (idleGeneration[key] ?? 0) + 1
        idleGeneration[key] = generation
        Task { [weak self] in
            try? await Task.sleep(for: Self.idleLifetime)
            await self?.expire(key, generation: generation)
        }
    }

    private func expire(_ key: String, generation: Int) async {
        guard idleGeneration[key] == generation, let session = sessions.removeValue(forKey: key) else { return }
        idleGeneration[key] = nil
        await session.logout()
        await session.close()
    }

    func closeAll(lane: IMAPPoolLane? = nil) {
        let keys = sessions.keys.filter { lane == nil || $0.hasSuffix("|\(lane!.rawValue)") }
        for key in keys {
            if let session = sessions.removeValue(forKey: key) { Task { await session.close() } }
            idleGeneration[key] = nil
        }
    }
}

/// Tracks whether any IMAP session is actively talking to Gmail (not parked in IDLE), so the window can show
/// background activity that has no progress UI of its own. Holds only a count and a start time.
@MainActor
final class IMAPActivity: ObservableObject {
    static let shared = IMAPActivity()
    /// When the current stretch of continuous IMAP activity began; nil when nothing is in flight.
    @Published private(set) var busySince: Date?

    nonisolated private static let state = OSAllocatedUnfairLock(initialState: (count: 0, since: Date?.none))

    /// Callable from any actor. Publishes the latest state on the main actor, so reordered hops cannot leave it stale.
    nonisolated static func update(by delta: Int) {
        state.withLock { current in
            current.count = max(0, current.count + delta)
            if current.count == 0 {
                current.since = nil
            } else if current.since == nil {
                current.since = Date()
            }
        }
        Task { @MainActor in
            let since = state.withLock { $0.since }
            if shared.busySince != since { shared.busySince = since }
        }
    }
}

/// One serial stage of loading a mailbox, reported so the UI can show what is happening.
struct MailboxLoadProgress: Sendable, Equatable {
    static let totalSteps = 6
    static let connecting = MailboxLoadProgress(step: 1, text: "Connecting securely to Gmail…")
    static let signingIn = MailboxLoadProgress(step: 2, text: "Signing in…")
    static let listingFolders = MailboxLoadProgress(step: 3, text: "Loading your folder list…")
    static let openingMailbox = MailboxLoadProgress(step: 4, text: "Opening the folder…")
    static let fetchingHeaders = MailboxLoadProgress(step: 5, text: "Fetching the newest messages…")
    static let signingOut = MailboxLoadProgress(step: 6, text: "Signing out…")
    // A folder search runs the same six stages in a different order after sign-in.
    static let searchOpeningFolder = MailboxLoadProgress(step: 3, text: "Opening the folder…")
    static let searching = MailboxLoadProgress(step: 4, text: "Gmail is searching this folder (large folders can take a while)…")
    static let searchFetchingHeaders = MailboxLoadProgress(step: 5, text: "Fetching the first matching messages…")

    // Opening a single message runs the same six stages: connect, sign in, open folder, read, fetch, sign out.
    static let bodyOpeningFolder = MailboxLoadProgress(step: 3, text: "Opening the folder…")
    static let bodyReadingStructure = MailboxLoadProgress(step: 4, text: "Reading the message structure…")
    static let bodyFetching = MailboxLoadProgress(step: 5, text: "Fetching the message text…")
    static let bodyFetchingImages = MailboxLoadProgress(step: 5, text: "Fetching inline images…")

    // A move, delete, or archive runs the same six stages: connect, sign in, open folder, apply the change, wait, sign out.
    static let actionOpeningFolder = MailboxLoadProgress(step: 3, text: "Opening the folder…")
    static func actionApplying(_ label: String) -> MailboxLoadProgress { MailboxLoadProgress(step: 4, text: label) }
    static let actionConfirming = MailboxLoadProgress(step: 5, text: "Waiting for Gmail to confirm…")

    let step: Int
    let text: String

    var displayText: String { "Step \(step) of \(Self.totalSteps) · \(text)" }
}

struct MailboxSnapshot: Sendable {
    let mailboxes: [MailMailbox]
    let messages: [MailMessage]
}

struct MailboxSearchSnapshot: Sendable {
    let matchingUIDs: [Int]
    let messages: [MailMessage]
}

struct InboxIdleUpdate: Sendable {
    let messageCount: Int
    let unreadCount: Int
    let hasNewMessages: Bool
    let hasMailboxChange: Bool
    let newestUID: Int?
    let newMessageCount: Int
    let newSubjects: [String]
}

struct InboxMonitorState: Sendable {
    let messageCount: Int
    let unreadCount: Int
    let latestUID: Int?
}

struct ForwardedAttachments: Sendable {
    let attachments: [MailAttachment]
    let skipped: [String]
}

struct FetchedMessageBody: Sendable {
    let content: String
    let isHTML: Bool
    let isPartial: Bool
    var attachments: [MailAttachmentInfo] = []
}

private enum IMAPError: LocalizedError {
    case connection(String)
    case protocolError(String)
    case authentication
    case noInbox
    case invalidSearchQuery
    case attachmentTooLarge
    case timeout
    case responseTooLarge
    case invalidCommandText

    var errorDescription: String? {
        switch self {
        case .connection(let detail): "Could not connect to Gmail: \(detail)"
        case .protocolError(let detail): "Gmail returned an unexpected IMAP response: \(detail)"
        case .authentication: "Gmail rejected the app password. Check the address and app password in Account Settings."
        case .noInbox: "Gmail did not return an Inbox mailbox."
        case .invalidSearchQuery: "Enter a Gmail search query without line breaks or control characters."
        case .attachmentTooLarge: "This attachment exceeds HackMail's 50 MiB download limit (measured as encoded in the email, about 37% larger than the file)."
        case .timeout: "Gmail did not respond in time. Check your connection and try again."
        case .invalidCommandText: "A value contained line breaks or control characters and was not sent to Gmail."
        case .responseTooLarge: "Gmail sent a response larger than HackMail accepts, so the request was stopped."
        }
    }
}

private actor IMAPSession {
    private enum Segment {
        case line(Data)
        case literal(Data)
    }

    private struct Response {
        let segments: [Segment]

        var lines: [String] {
            segments.compactMap {
                guard case .line(let data) = $0 else { return nil }
                return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
            }
        }
    }

    // Network safety limits. A stalled server must not hang a request forever, and a hostile or
    // buggy server must not be able to grow memory without bound.
    private static let connectTimeout: Duration = .seconds(20)
    private static let defaultReceiveTimeout: Duration = .seconds(30)
    private static let logoutReceiveTimeout: Duration = .seconds(3)
    private static let searchReceiveTimeout: Duration = .seconds(180)
    private static let maximumLineBytes = 2 * 1024 * 1024
    private static let maximumLiteralBytes = 56 * 1024 * 1024
    private static let maximumResponseBytes = 64 * 1024 * 1024

    private static let log = Logger(subsystem: "HackMail", category: "IMAPTiming")
    /// Process-wide session numbering and live-session count, used only to label timing logs.
    private static let counters = OSAllocatedUnfairLock(initialState: (nextID: 1, active: 0))
    private let sessionID: Int
    private let purpose: String
    private var isCounted = false
    private var isBusy = false
    /// The mailbox this connection currently has selected (reused connections skip a repeat SELECT).
    private(set) var selectedPath: String?
    private var workGeneration = 0
    private var isOpening = false
    private var sessionStart = ContinuousClock.now

    init(purpose: String) {
        self.sessionID = Self.counters.withLock { state in
            defer { state.nextID += 1 }
            return state.nextID
        }
        // Function name only, e.g. "fetchMailbox(email:...)" -> "fetchMailbox"; never arguments.
        self.purpose = String(purpose.prefix { $0 != "(" })
    }

    /// Marks this session as actively working (or parked in IDLE). Never re-marks a session that has closed.
    private func setBusy(_ busy: Bool) {
        guard busy != isBusy else { return }
        if busy && !isCounted { return }
        isBusy = busy
        IMAPActivity.update(by: busy ? 1 : -1)
    }

    /// "s7 fetchMailbox active=3": which session, which operation, how many sessions are open now.
    private var logTag: String {
        let active = Self.counters.withLock { $0.active }
        return "s\(sessionID) \(purpose) active=\(active)"
    }
    private let queue = DispatchQueue(label: "HackMail.GmailIMAP")
    private var receiveTimeout: Duration = IMAPSession.defaultReceiveTimeout
    private var progress: (@Sendable (MailboxLoadProgress) -> Void)?
    private var connection: NWConnection?
    private var buffered = Data()
    private var nextTag = 1
    private var capabilities: Set<String> = []
    private var activeIdleTag: String?
    private var didSendIdleDone = false

    func setProgress(_ progress: (@Sendable (MailboxLoadProgress) -> Void)?) {
        self.progress = progress
    }

    func report(_ step: MailboxLoadProgress) {
        progress?(step)
    }

    func open(email: String, password: String) async throws {
        isOpening = true
        defer { isOpening = false }
        if !isCounted {
            isCounted = true
            Self.counters.withLock { $0.active += 1 }
        }
        setBusy(true)
        sessionStart = ContinuousClock.now
        Self.log.info("[\(self.logTag, privacy: .public)] session start")
        report(.connecting)
        let endpoint = NWEndpoint.Host("imap.gmail.com")
        guard let port = NWEndpoint.Port(rawValue: 993) else {
            throw IMAPError.connection("Invalid IMAP port.")
        }
        let connection = NWConnection(host: endpoint, port: port, using: .tls)
        self.connection = connection
        let connectStart = ContinuousClock.now
        let deadline = ConnectionDeadline(after: Self.connectTimeout, connection: connection)
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.stateUpdateHandler = nil
                        continuation.resume()
                    case .failed(let error):
                        connection.stateUpdateHandler = nil
                        continuation.resume(throwing: IMAPError.connection(error.localizedDescription))
                    case .cancelled:
                        connection.stateUpdateHandler = nil
                        continuation.resume(throwing: IMAPError.connection("Connection was cancelled."))
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
        } catch {
            throw deadline.finish() ? IMAPError.timeout : error
        }
        deadline.finish()
        Self.log.info("[\(self.logTag, privacy: .public)] connect+TLS \(Self.seconds(ContinuousClock.now - connectStart), privacy: .public)s")

        let greeting = try await readLine()
        guard greeting.uppercased().contains("* OK") else {
            throw IMAPError.protocolError(greeting)
        }
        report(.signingIn)
        do {
            _ = try await command("LOGIN \(try quote(email)) \(try quote(password))")
        } catch IMAPError.protocolError(let detail) where detail.localizedCaseInsensitiveContains("NO") || detail.localizedCaseInsensitiveContains("AUTHENTICATIONFAILED") {
            throw IMAPError.authentication
        }
    }

    func fetchMailboxes() async throws -> [MailMailbox] {
        report(.listingFolders)
        let response = try await command("LIST \"\" \"*\"")
        return response.lines.compactMap(IMAPServerResponseParser.parseMailbox)
            .filter { !$0.attributes.contains(where: { $0.caseInsensitiveCompare("\\Noselect") == .orderedSame }) }
            .sorted { left, right in
                if left.isInbox != right.isInbox { return left.isInbox }
                return left.name.localizedCaseInsensitiveCompare(right.name) == .orderedAscending
            }
    }

    func fetchMailbox(path: String, limit: Int) async throws -> [MailMessage] {
        // Fetch the newest messages by sequence number. UID SEARCH ALL returns every UID in the
        // mailbox, which is slow (and a huge single response) for large folders like Archive.
        report(.openingMailbox)
        let total = try await selectMailboxAndGetMessageCount(path: path)
        guard total > 0 else { return [] }
        report(.fetchingHeaders)
        let first = max(1, total - max(1, limit) + 1)
        let response = try await command("FETCH \(first):\(total) (UID FLAGS INTERNALDATE ENVELOPE BODYSTRUCTURE)")
        let parseStart = ContinuousClock.now
        let parsed = response.lines.compactMap { IMAPServerResponseParser.parseMessage($0, mailboxPath: path) }
            .sorted { $0.id > $1.id }
        Self.log.info("[\(self.logTag, privacy: .public)] parse headers: \(parsed.count, privacy: .public) messages in \(Self.seconds(ContinuousClock.now - parseStart), privacy: .public)s")
        return parsed
    }

    func searchUIDs(after lastUID: Int?) async throws -> [Int] {
        let searchCommand: String
        if let lastUID, lastUID >= 0, lastUID < Int(UInt32.max) {
            searchCommand = "UID SEARCH UID \(lastUID + 1):*"
        } else {
            searchCommand = "UID SEARCH ALL"
        }
        let response = try await command(searchCommand)
        return IMAPServerResponseParser.parseSearchUIDs(response.lines, greaterThan: lastUID)
    }

    func unseenMessageCount() async throws -> Int {
        let response = try await command("UID SEARCH UNSEEN")
        return IMAPServerResponseParser.parseSearchUIDs(response.lines).count
    }

    func searchMailbox(path: String, query: String) async throws -> [Int] {
        report(.searchOpeningFolder)
        try await selectMailbox(path: path)
        report(.searching)
        // Gmail sends nothing until the search finishes, which can take a long time on a big folder.
        // Allow a generous silent period; the user can still cancel from the UI.
        receiveTimeout = Self.searchReceiveTimeout
        defer { receiveTimeout = Self.defaultReceiveTimeout }
        let response = try await command("UID SEARCH X-GM-RAW \(try quote(GmailSearchQuery.normalized(query)))")
        return IMAPServerResponseParser.parseSearchUIDs(response.lines).sorted(by: >)
    }

    func fetchMessages(uids: [Int], mailboxPath: String) async throws -> [MailMessage] {
        guard !uids.isEmpty else { return [] }
        try await selectMailbox(path: mailboxPath)
        let uidSet = uids.map(String.init).joined(separator: ",")
        let response = try await command("UID FETCH \(uidSet) (UID FLAGS INTERNALDATE ENVELOPE BODYSTRUCTURE)")
        return response.lines.compactMap { IMAPServerResponseParser.parseMessage($0, mailboxPath: mailboxPath) }
            .sorted { $0.id > $1.id }
    }

    func selectMailbox(path: String) async throws {
        _ = try await selectMailboxAndGetMessageCount(path: path)
    }

    func selectMailboxAndGetMessageCount(path: String) async throws -> Int {
        selectedPath = nil
        let selected = try await command("SELECT \(try quote(path))")
        guard selected.lines.contains(where: { $0.localizedCaseInsensitiveContains("EXISTS") }) ||
                selected.lines.contains(where: { $0.localizedCaseInsensitiveContains("READ-WRITE") }) else {
            throw IMAPError.protocolError("Could not select mailbox \(path).")
        }
        selectedPath = path
        return IMAPServerResponseParser.parseExistsCount(selected.lines) ?? 0
    }

    var isOpen: Bool { connection != nil }

    /// A pooled connection is busy only while an operation runs, never while it sits idle between clicks.
    @discardableResult
    func beginWork() -> Int {
        workGeneration += 1
        setBusy(true)
        return workGeneration
    }

    /// Closes the connection if the operation that was cancelled is still running (and is past login), so a stuck
    /// request is eventually abandoned while a request that merely finished slowly keeps its warm connection.
    func closeIfStillWorking(_ generation: Int) {
        guard isBusy, workGeneration == generation, !isOpening else { return }
        close()
    }
    func endWork() {
        progress = nil
        if buffered.isEmpty { buffered = Data() } // give back the read buffer's capacity between clicks
        setBusy(false)
    }

    /// First command of a pipelined request on a reused connection: SELECT when the mailbox differs, otherwise a
    /// NOOP, which makes Gmail report messages that arrived since the last command before the next one runs.
    private func mailboxPrelude(_ path: String) throws -> (command: String, selects: Bool) {
        selectedPath == path ? ("NOOP", false) : ("SELECT \(try quote(path))", true)
    }

    private func acceptPrelude(_ response: Response, path: String, selects: Bool) throws {
        guard selects else { return }
        selectedPath = nil
        guard response.lines.contains(where: { $0.localizedCaseInsensitiveContains("EXISTS") || $0.localizedCaseInsensitiveContains("READ-WRITE") }) else {
            throw IMAPError.protocolError("Could not select mailbox \(path).")
        }
        selectedPath = path
    }

    /// Sets \Seen and, if asked, reads the mailbox's unread count: select/NOOP, STORE and SEARCH pipelined into one
    /// round trip. Idempotent, so safe to retry.
    func markAsRead(mailboxPath: String, uid: Int, countUnread: Bool) async throws -> Int? {
        let prelude = try mailboxPrelude(mailboxPath)
        var commands = [prelude.command, "UID STORE \(uid) +FLAGS.SILENT (\\Seen)"]
        if countUnread { commands.append("UID SEARCH UNSEEN") }
        let responses = try await pipeline(commands)
        try acceptPrelude(responses[0], path: mailboxPath, selects: prelude.selects)
        guard countUnread else { return nil }
        return IMAPServerResponseParser.parseSearchUIDs(responses[2].lines).count
    }

    func waitForInboxExists(after initialCount: Int, timeout: Duration) async throws -> (messageCount: Int, sawNewMessage: Bool, hasMailboxChange: Bool) {
        try await loadCapabilities()
        guard capabilities.contains("IDLE") else {
            throw IMAPError.protocolError("This Gmail server does not support IMAP IDLE.")
        }

        let tag = String(format: "A%04d", nextTag)
        nextTag += 1
        activeIdleTag = tag
        didSendIdleDone = false
        // IDLE is silent until something changes; allow the full keepalive window plus grace.
        receiveTimeout = timeout + .seconds(90)
        setBusy(false) // Parked in IDLE: waiting for Gmail to push a change is not activity.
        try await send("\(tag) IDLE\r\n")
        let continuation = try await readLine()
        guard continuation.hasPrefix("+") else {
            throw IMAPError.protocolError(continuation)
        }

        let timeoutTask = Task {
            do {
                try await Task.sleep(for: timeout)
                try await self.finishIdle(tag: tag)
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
        defer {
            setBusy(true)
            timeoutTask.cancel()
            receiveTimeout = Self.defaultReceiveTimeout
            activeIdleTag = nil
            didSendIdleDone = false
        }

        var latestCount = initialCount
        var sawNewMessage = false
        var hasMailboxChange = false
        while true {
            let line = try await readLine()
            if line.uppercased().hasPrefix("* BYE") {
                throw IMAPError.connection(line)
            }
            if let existsCount = IMAPServerResponseParser.parseExistsCount([line]) {
                if existsCount != latestCount {
                    hasMailboxChange = true
                    if existsCount > latestCount { sawNewMessage = true }
                    try await finishIdle(tag: tag)
                }
                latestCount = existsCount
            }
            let uppercasedLine = line.uppercased()
            if (uppercasedLine.contains(" FETCH ") && uppercasedLine.contains(" FLAGS ")) || uppercasedLine.contains(" EXPUNGE") {
                hasMailboxChange = true
                try await finishIdle(tag: tag)
            }
            if line.hasPrefix("\(tag) ") {
                let response = line.dropFirst(tag.count + 1).uppercased()
                if response.hasPrefix("NO") || response.hasPrefix("BAD") {
                    throw IMAPError.protocolError(line)
                }
                return (latestCount, sawNewMessage, hasMailboxChange)
            }
        }
    }

    private func finishIdle(tag: String) async throws {
        guard activeIdleTag == tag, !didSendIdleDone else { return }
        didSendIdleDone = true
        try await send("DONE\r\n")
    }

    /// Fetches the readable body of one message. When `hint` (the BODYSTRUCTURE that arrived with the list entry)
    /// is available no structure request is needed, and the mailbox select (or a NOOP on a reused connection) is
    /// pipelined with the body fetch, so a click costs one round trip on a warm connection.
    func fetchBody(mailboxPath: String, uid: Int, full: Bool, preferHTML: Bool, hint: MessageStructureHint?) async throws -> FetchedMessageBody {
        // Regular attachment bytes are fetched only after an explicit user action; here only the chosen text
        // part and its CID images are read.
        if let hint, IMAPMIMEPartSelector.preferredTextPart(in: hint.textParts, preferHTML: preferHTML) == nil {
            // No text part (for example only an attachment, sent with a blank body): nothing to fetch.
            return FetchedMessageBody(content: "", isHTML: false, isPartial: false, attachments: hint.attachments)
        }
        let prelude = try mailboxPrelude(mailboxPath)

        if let hint, let bodyPart = IMAPMIMEPartSelector.preferredTextPart(in: hint.textParts, preferHTML: preferHTML) {
            report(.bodyFetching)
            let responses = try await pipeline([prelude.command, "UID FETCH \(uid) (\(Self.bodySectionSpecifier(bodyPart, full: full)))"])
            try acceptPrelude(responses[0], path: mailboxPath, selects: prelude.selects)
            return try await completeBody(uid: uid, response: responses[1], bodyPart: bodyPart, attachments: hint.attachments, full: full)
        }

        // No hint: resolve MIME metadata first (still pipelined with the select).
        report(.bodyReadingStructure)
        let responses = try await pipeline([prelude.command, "UID FETCH \(uid) (BODYSTRUCTURE)"])
        try acceptPrelude(responses[0], path: mailboxPath, selects: prelude.selects)
        let structureResponse = responses[1]
        guard let structure = Self.parseBodyStructure(structureResponse.lines) else {
            throw IMAPError.protocolError("Gmail returned no message structure.")
        }
        let attachments = IMAPAttachmentParser.parse(structureResponse.lines)
        guard let bodyPart = Self.preferredTextPart(in: structure, preferHTML: preferHTML) else {
            return FetchedMessageBody(content: "", isHTML: false, isPartial: false, attachments: attachments)
        }
        report(.bodyFetching)
        let bodyResponse = try await command("UID FETCH \(uid) (\(Self.bodySectionSpecifier(bodyPart, full: full)))")
        return try await completeBody(uid: uid, response: bodyResponse, bodyPart: bodyPart, attachments: attachments, full: full)
    }

    private static func bodySectionSpecifier(_ bodyPart: IMAPTextPart, full: Bool) -> String {
        let section = bodyPart.section.isEmpty ? "TEXT" : bodyPart.section
        return full ? "BODY.PEEK[\(section)]" : "BODY.PEEK[\(section)]<0.65536>"
    }

    private func completeBody(uid: Int, response: Response, bodyPart: IMAPTextPart, attachments: [MailAttachmentInfo], full: Bool) async throws -> FetchedMessageBody {
        guard let literal = response.segments.compactMap({ segment -> Data? in
            guard case .literal(let data) = segment else { return nil }
            return data
        }).first else {
            // An empty text part can come back as "" or NIL instead of a zero-length literal.
            guard response.lines.contains(where: { $0.uppercased().contains("BODY[") }) else {
                throw IMAPError.protocolError("Gmail returned no message body.")
            }
            return FetchedMessageBody(content: "", isHTML: bodyPart.isHTML, isPartial: false, attachments: attachments)
        }
        let fetchedBody = Self.decodeBody(
            literal,
            transferEncoding: bodyPart.transferEncoding,
            charset: bodyPart.charset,
            isHTML: bodyPart.isHTML,
            isPartial: !full && literal.count >= 65_536
        )
        guard bodyPart.isHTML, !bodyPart.inlineImages.isEmpty else {
            return FetchedMessageBody(
                content: fetchedBody.content,
                isHTML: fetchedBody.isHTML,
                isPartial: fetchedBody.isPartial,
                attachments: attachments
            )
        }
        report(.bodyFetchingImages)
        let inlineImages = try await fetchInlineImages(uid: uid, parts: bodyPart.inlineImages)
        let html = IMAPInlineImageResolver.replacingCIDReferences(in: fetchedBody.content, with: inlineImages)
        return FetchedMessageBody(content: html, isHTML: true, isPartial: fetchedBody.isPartial, attachments: attachments)
    }

    func fetchAttachment(uid: Int, section: String, transferEncoding: String, maximumBytes: Int) async throws -> Data {
        guard section.range(of: #"^[0-9]+(?:\.[0-9]+)*$"#, options: .regularExpression) != nil else {
            throw IMAPError.protocolError("Gmail returned an invalid attachment part number.")
        }
        let response = try await command("UID FETCH \(uid) (BODY.PEEK[\(section)])")
        guard let encoded = response.segments.compactMap({ segment -> Data? in
            guard case .literal(let data) = segment else { return nil }
            return data
        }).first else {
            throw IMAPError.protocolError("Gmail returned no attachment data.")
        }
        let decoded = Self.decodeTransferData(encoded, encoding: transferEncoding)
        guard decoded.count <= maximumBytes else { throw IMAPError.attachmentTooLarge }
        return decoded
    }

    private func fetchInlineImages(uid: Int, parts: [IMAPInlineImage]) async throws -> [String: String] {
        let maximumInlineBytes = 4 * 1024 * 1024
        var declaredBytes = 0
        var eligible: [IMAPInlineImage] = []
        for part in parts where part.size >= 0 {
            guard declaredBytes + part.size <= maximumInlineBytes else { continue }
            declaredBytes += part.size
            eligible.append(part)
        }
        guard !eligible.isEmpty else { return [:] }

        let sections = eligible.map { "BODY.PEEK[\($0.section)]" }.joined(separator: " ")
        let response = try await command("UID FETCH \(uid) (\(sections))")
        var currentSection: String?
        var literals: [String: Data] = [:]
        for segment in response.segments {
            switch segment {
            case .line(let data):
                currentSection = Self.fetchedBodySection(in: String(decoding: data, as: UTF8.self))
            case .literal(let data):
                if let currentSection { literals[currentSection] = data }
                currentSection = nil
            }
        }

        var result: [String: String] = [:]
        var actualBytes = 0
        for part in eligible {
            guard let encoded = literals[part.section] else { continue }
            let data = Self.decodeTransferData(encoded, encoding: part.transferEncoding)
            guard actualBytes + data.count <= maximumInlineBytes else { continue }
            actualBytes += data.count
            result[part.contentID] = "data:\(part.mimeType);base64,\(data.base64EncodedString())"
        }
        return result
    }

    private static func fetchedBodySection(in line: String) -> String? {
        let pattern = #"(?i)BODY\[([^\]]+)\](?:<\d+>)?\s+\{\d+\}$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)),
              let range = Range(match.range(at: 1), in: line) else { return nil }
        return String(line[range])
    }

    private static func decodeTransferData(_ data: Data, encoding: String) -> Data {
        switch encoding.lowercased() {
        case "base64":
            let compact = String(decoding: data, as: UTF8.self).filter { !$0.isWhitespace }
            return Data(base64Encoded: compact, options: .ignoreUnknownCharacters) ?? data
        case "quoted-printable":
            return decodeQuotedPrintable(String(decoding: data, as: UTF8.self)) ?? data
        default:
            return data
        }
    }

    func archive(uid: Int) async throws {
        try await archive(uids: [uid])
    }

    func archive(uids: [Int]) async throws {
        guard let uidSet = makeUIDSet(uids) else { return }
        try await loadCapabilities()
        guard capabilities.contains("X-GM-EXT-1") else {
            throw IMAPError.protocolError("Gmail's label extension is unavailable; archive was not performed.")
        }
        _ = try await command("UID STORE \(uidSet) -X-GM-LABELS.SILENT (\\Inbox)")
    }

    func setStarred(uid: Int, starred: Bool) async throws {
        try await setStarred(uids: [uid], starred: starred)
    }

    func setStarred(uids: [Int], starred: Bool) async throws {
        guard let uidSet = makeUIDSet(uids) else { return }
        let operation = starred ? "+FLAGS.SILENT" : "-FLAGS.SILENT"
        _ = try await command("UID STORE \(uidSet) \(operation) (\\Flagged)")
    }

    func move(uid: Int, to destination: String) async throws {
        try await move(uids: [uid], to: destination)
    }

    func move(uids: [Int], to destination: String) async throws {
        guard let uidSet = makeUIDSet(uids) else { return }
        try await loadCapabilities()
        if capabilities.contains("MOVE") {
            let moveCommand = "UID MOVE \(uidSet) \(try quote(destination))"
            Self.log.info("[\(self.logTag, privacy: .public)] UID MOVE of \(uids.count, privacy: .public) messages, command \(moveCommand.utf8.count, privacy: .public) bytes")
            do {
                _ = try await command(moveCommand)
            } catch IMAPError.protocolError(let detail) where detail.localizedCaseInsensitiveContains("SYSTEM ERROR") {
                // UID MOVE is atomic and keyed by the source UID, so a single retry is safe:
                // if Gmail completed the first attempt but returned a transient error, the
                // second command simply finds no source UID to move.
                _ = try await command(moveCommand)
            }
        } else if capabilities.contains("UIDPLUS") {
            _ = try await command("UID COPY \(uidSet) \(try quote(destination))")
            _ = try await command("UID STORE \(uidSet) +FLAGS.SILENT (\\Deleted)")
            _ = try await command("UID EXPUNGE \(uidSet)")
        } else {
            throw IMAPError.protocolError("This Gmail server does not support a safe move operation.")
        }
    }

    func permanentlyDelete(uid: Int) async throws {
        try await permanentlyDelete(uids: [uid])
    }

    func permanentlyDelete(uids: [Int]) async throws {
        guard let uidSet = makeUIDSet(uids) else { return }
        try await loadCapabilities()
        guard capabilities.contains("UIDPLUS") else {
            throw IMAPError.protocolError("This Gmail server does not support safe permanent deletion.")
        }
        _ = try await command("UID STORE \(uidSet) +FLAGS.SILENT (\\Deleted)")
        _ = try await command("UID EXPUNGE \(uidSet)")
    }

    private func makeUIDSet(_ uids: [Int]) -> String? {
        IMAPUIDSet.make(uids)
    }

    private func loadCapabilities() async throws {
        guard capabilities.isEmpty else { return }
        let response = try await command("CAPABILITY")
        capabilities = Set(response.lines
            .filter { $0.uppercased().hasPrefix("* CAPABILITY") }
            .flatMap { $0.split(whereSeparator: \.isWhitespace).dropFirst(2).map { $0.uppercased() } })
    }

    /// Best effort: by now the real work has succeeded, so a slow or dropped reply to LOGOUT (Gmail may close the
    /// connection right after BYE) must neither delay the result for long nor turn it into an error.
    func logout() async {
        guard connection != nil else { return }
        receiveTimeout = Self.logoutReceiveTimeout
        _ = try? await command("LOGOUT")
    }

    func close() {
        if isCounted {
            Self.log.info("[\(self.logTag, privacy: .public)] session end, lifetime \(Self.seconds(ContinuousClock.now - self.sessionStart), privacy: .public)s")
            setBusy(false)
            isCounted = false
            Self.counters.withLock { $0.active -= 1 }
        }
        connection?.cancel()
        connection = nil
        buffered.removeAll(keepingCapacity: false)
    }

    private func command(_ command: String) async throws -> Response {
        let verb = Self.logVerb(command)
        let started = ContinuousClock.now
        do {
            return try await runCommand(command)
        } catch {
            // Kind only: server text and our arguments can contain folder names or addresses.
            Self.log.error("[\(self.logTag, privacy: .public)] \(verb, privacy: .public) FAILED after \(Self.seconds(ContinuousClock.now - started), privacy: .public)s: \(Self.failureKind(error), privacy: .public)")
            throw error
        }
    }

    private static func failureKind(_ error: Error) -> String {
        switch error {
        case IMAPError.connection(let detail): "connection: \(detail)"
        case IMAPError.timeout: "timeout"
        case IMAPError.protocolError: "server rejected the command"
        case IMAPError.responseTooLarge: "response too large"
        case is CancellationError: "cancelled"
        default: String(describing: type(of: error))
        }
    }

    private func runCommand(_ command: String) async throws -> Response {
        try await runPipeline([command])[0]
    }

    /// Sends several commands in one write and then reads each tagged response in order, saving a round trip
    /// per extra command. If this throws, the remaining responses are unread, so the session must be discarded.
    private func pipeline(_ commands: [String]) async throws -> [Response] {
        let verb = commands.map(Self.logVerb).joined(separator: "+")
        let started = ContinuousClock.now
        do {
            return try await runPipeline(commands)
        } catch {
            Self.log.error("[\(self.logTag, privacy: .public)] \(verb, privacy: .public) FAILED after \(Self.seconds(ContinuousClock.now - started), privacy: .public)s: \(Self.failureKind(error), privacy: .public)")
            throw error
        }
    }

    private func runPipeline(_ commands: [String]) async throws -> [Response] {
        var pending: [(tag: String, verb: String, started: ContinuousClock.Instant)] = []
        var payload = ""
        for command in commands {
            let tag = String(format: "A%04d", nextTag)
            nextTag += 1
            payload += "\(tag) \(command)\r\n"
            pending.append((tag, Self.logVerb(command), ContinuousClock.now))
        }
        try await send(payload)
        var responses: [Response] = []
        for item in pending {
            responses.append(try await readResponse(tag: item.tag, verb: item.verb, started: item.started))
        }
        return responses
    }

    private func readResponse(tag: String, verb: String, started: ContinuousClock.Instant) async throws -> Response {
        var firstLineAt: ContinuousClock.Instant?
        var segments: [Segment] = []
        var responseBytes = 0
        while true {
            let line = try await readLineData()
            if firstLineAt == nil { firstLineAt = ContinuousClock.now }
            segments.append(.line(line))
            responseBytes += line.count
            let text = String(decoding: line, as: UTF8.self)
            if let literalCount = Self.literalLength(in: text) {
                responseBytes += max(0, literalCount)
                guard literalCount <= Self.maximumLiteralBytes, responseBytes <= Self.maximumResponseBytes else {
                    throw IMAPError.responseTooLarge
                }
                segments.append(.literal(try await readExactly(literalCount)))
            }
            guard responseBytes <= Self.maximumResponseBytes else { throw IMAPError.responseTooLarge }
            if text.hasPrefix("\(tag) ") {
                let status = text.dropFirst(tag.count + 1).uppercased()
                if status.hasPrefix("NO") || status.hasPrefix("BAD") {
                    throw IMAPError.protocolError(text.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                let done = ContinuousClock.now
                Self.log.info("[\(self.logTag, privacy: .public)] \(verb, privacy: .public): first byte \(Self.seconds(firstLineAt.map { $0 - started } ?? .zero), privacy: .public)s, total \(Self.seconds(done - started), privacy: .public)s, \(responseBytes, privacy: .public) bytes")
                return Response(segments: segments)
            }
        }
    }

    /// Command name only (never arguments, which can hold credentials, folder names, or search text).
    private static func logVerb(_ command: String) -> String {
        let words = command.split(separator: " ", maxSplits: 2).map { $0.uppercased() }
        guard let first = words.first else { return "?" }
        if first == "UID", words.count > 1 { return "UID \(words[1])" }
        return first
    }

    private static func seconds(_ duration: Duration) -> String {
        let parts = duration.components
        return String(format: "%.2f", Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
    }

    private func send(_ string: String) async throws {
        guard let connection else { throw IMAPError.connection("Not connected.") }
        let data = Data(string.utf8)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: IMAPError.connection(error.localizedDescription)) }
                else { continuation.resume() }
            })
        }
    }

    private func readLine() async throws -> String {
        String(decoding: try await readLineData(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func readLineData() async throws -> Data {
        let delimiter = Data([0x0D, 0x0A])
        while true {
            if let range = buffered.range(of: delimiter) {
                let line = buffered.subdata(in: buffered.startIndex..<range.lowerBound)
                buffered.removeSubrange(buffered.startIndex..<range.upperBound)
                return line
            }
            guard buffered.count <= Self.maximumLineBytes else { throw IMAPError.responseTooLarge }
            try await receiveMore()
        }
    }

    private func readExactly(_ count: Int) async throws -> Data {
        guard count >= 0 else { throw IMAPError.protocolError("Invalid literal length.") }
        guard count <= Self.maximumLiteralBytes else { throw IMAPError.responseTooLarge }
        while buffered.count < count { try await receiveMore() }
        let result = buffered.prefix(count)
        buffered.removeFirst(count)
        return Data(result)
    }

    private func receiveMore() async throws {
        guard let connection else { throw IMAPError.connection("Connection closed.") }
        let deadline = ConnectionDeadline(after: receiveTimeout, connection: connection)
        let chunk: Data
        do {
            chunk = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { content, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: IMAPError.connection(error.localizedDescription))
                    } else if let content, !content.isEmpty {
                        continuation.resume(returning: content)
                    } else if isComplete {
                        continuation.resume(throwing: IMAPError.connection("Gmail closed the connection."))
                    } else {
                        continuation.resume(throwing: IMAPError.connection("Gmail returned an empty response."))
                    }
                }
            }
        } catch {
            throw deadline.finish() ? IMAPError.timeout : error
        }
        deadline.finish()
        buffered.append(chunk)
    }

    private func quote(_ value: String) throws -> String {
        try IMAPCommandText.quote(value)
    }

    private static func literalLength(in line: String) -> Int? {
        guard let close = line.lastIndex(of: "}"), close == line.index(before: line.endIndex),
              let open = line[..<close].lastIndex(of: "{") else { return nil }
        let digits = line[line.index(after: open)..<close].trimmingCharacters(in: CharacterSet(charactersIn: "+"))
        return Int(digits)
    }

    /// Text parts and attachments from a FETCH line that carries BODYSTRUCTURE; nil if none could be parsed.
    fileprivate static func structureHint(from lines: [String]) -> MessageStructureHint? {
        guard let structure = parseBodyStructure(lines) else { return nil }
        return MessageStructureHint(
            textParts: textParts(in: structure, section: ""),
            attachments: IMAPAttachmentParser.parse(lines)
        )
    }

    private static func parseBodyStructure(_ lines: [String]) -> IMAPValue? {
        for line in lines {
            let tokens = IMAPTokenizer(line).tokens
            guard tokens.count > 4, tokens[0] == .atom("*"), tokens[2] == .atom("FETCH") else { continue }
            var cursor = 4
            while cursor < tokens.count, tokens[cursor] != .rightParen {
                guard case .atom(let key) = tokens[cursor] else { cursor += 1; continue }
                cursor += 1
                guard let value = IMAPTokenizer.parseValue(tokens, cursor: &cursor) else { break }
                if key.uppercased() == "BODYSTRUCTURE" { return value }
            }
        }
        return nil
    }

    private static func preferredTextPart(in structure: IMAPValue, preferHTML: Bool) -> IMAPTextPart? {
        let parts = textParts(in: structure, section: "")
        return IMAPMIMEPartSelector.preferredTextPart(in: parts, preferHTML: preferHTML)
    }

    private static func textParts(in value: IMAPValue, section: String, relatedImages: [IMAPInlineImage] = []) -> [IMAPTextPart] {
        guard case .list(let values) = value, !values.isEmpty else { return [] }

        var childStructures: [IMAPValue] = []
        for value in values {
            guard case .list = value else { break }
            childStructures.append(value)
        }
        if !childStructures.isEmpty {
            let subtype = values.dropFirst(childStructures.count).first?.stringValue?.lowercased()
            var nestedInlineImages = relatedImages
            if subtype == "related" {
                nestedInlineImages.append(contentsOf: childStructures.enumerated().flatMap { index, child in
                    let childSection = section.isEmpty ? String(index + 1) : "\(section).\(index + 1)"
                    return inlineImages(in: child, section: childSection)
                })
            }
            return childStructures.enumerated().flatMap { index, child in
                let childSection = section.isEmpty ? String(index + 1) : "\(section).\(index + 1)"
                return textParts(in: child, section: childSection, relatedImages: nestedInlineImages)
            }
        }

        guard values.count >= 7,
              let type = values[0].stringValue?.lowercased(),
              type == "text",
              let subtype = values[1].stringValue?.lowercased(),
              subtype == "plain" || subtype == "html" else { return [] }

        let parameters = parameterDictionary(values[2])
        let trailing = values.dropFirst(min(7, values.count))
        let disposition = trailing.compactMap { candidate -> (String, [String: String])? in
            guard case .list(let parts) = candidate, let name = parts.first?.stringValue?.lowercased(),
                  name == "attachment" || name == "inline" else { return nil }
            return (name, parts.dropFirst().first.map(parameterDictionary) ?? [:])
        }.first
        let filename = parameters["name"] ?? disposition?.1["filename"]
        guard disposition?.0 != "attachment", filename == nil else { return [] }

        return [IMAPTextPart(
            section: section,
            isHTML: subtype == "html",
            transferEncoding: values[5].stringValue?.lowercased() ?? "7bit",
            charset: parameters["charset"],
            inlineImages: relatedImages
        )]
    }

    private static func inlineImages(in value: IMAPValue, section: String) -> [IMAPInlineImage] {
        guard case .list(let values) = value, !values.isEmpty else { return [] }
        var childStructures: [IMAPValue] = []
        for value in values {
            guard case .list = value else { break }
            childStructures.append(value)
        }
        if !childStructures.isEmpty {
            return childStructures.enumerated().flatMap { index, child in
                let childSection = section.isEmpty ? String(index + 1) : "\(section).\(index + 1)"
                return inlineImages(in: child, section: childSection)
            }
        }

        guard values.count >= 7,
              let type = values[0].stringValue?.lowercased(), type == "image",
              let subtype = values[1].stringValue?.lowercased(),
              let rawContentID = values[3].stringValue, !rawContentID.isEmpty,
              let size = values[6].stringValue.flatMap(Int.init) else { return [] }
        let trailing = values.dropFirst(min(7, values.count))
        let disposition = trailing.compactMap { candidate -> String? in
            guard case .list(let parts) = candidate else { return nil }
            return parts.first?.stringValue?.lowercased()
        }.first
        guard disposition != "attachment" else { return [] }
        let contentID = rawContentID.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        return [IMAPInlineImage(
            section: section,
            contentID: contentID,
            mimeType: "image/\(subtype)",
            transferEncoding: values[5].stringValue?.lowercased() ?? "7bit",
            size: size
        )]
    }

    private static func parameterDictionary(_ value: IMAPValue) -> [String: String] {
        guard case .list(let values) = value else { return [:] }
        var result: [String: String] = [:]
        var index = 0
        while index + 1 < values.count {
            if let key = values[index].stringValue?.lowercased(), let value = values[index + 1].stringValue {
                result[key] = value
            }
            index += 2
        }
        return result
    }

    private static func decodeBody(_ data: Data, transferEncoding: String, charset: String?, isHTML: Bool, isPartial: Bool) -> FetchedMessageBody {
        let decodedData: Data
        switch transferEncoding.lowercased() {
        case "base64":
            let compact = String(decoding: data, as: UTF8.self).filter { !$0.isWhitespace }
            decodedData = Data(base64Encoded: compact, options: .ignoreUnknownCharacters) ?? data
        case "quoted-printable":
            decodedData = decodeQuotedPrintable(String(decoding: data, as: UTF8.self)) ?? data
        default:
            decodedData = data
        }
        let text: String
        if let charset {
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            let stringEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
            text = String(data: decodedData, encoding: stringEncoding) ?? String(decoding: decodedData, as: UTF8.self)
        } else {
            text = String(data: decodedData, encoding: .utf8) ?? String(decoding: decodedData, as: UTF8.self)
        }
        return FetchedMessageBody(content: isHTML ? text : stripLeadingMIMEHeaders(text), isHTML: isHTML, isPartial: isPartial)
    }

    private static func stripLeadingMIMEHeaders(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        let headerPattern = #"(?i)^(content-type|content-transfer-encoding|content-disposition|mime-version|content-id):"#
        var sawMIMEHeader = false
        for (index, line) in lines.enumerated() {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if sawMIMEHeader {
                    return lines.dropFirst(index + 1).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                }
                continue
            }
            if line.range(of: headerPattern, options: .regularExpression) != nil || (sawMIMEHeader && line.first?.isWhitespace == true) {
                sawMIMEHeader = true
                continue
            }
            return text
        }
        return text
    }

    private static func decodeQuotedPrintable(_ value: String) -> Data? {
        var bytes: [UInt8] = []
        let input = Array(value.utf8)
        var index = 0
        while index < input.count {
            if input[index] == 61, index + 2 < input.count, input[index + 1] == 13, input[index + 2] == 10 {
                index += 3
            } else if input[index] == 61, index + 1 < input.count, input[index + 1] == 10 {
                index += 2
            } else if input[index] == 61, index + 2 < input.count,
               let byte = UInt8(String(bytes: input[(index + 1)...(index + 2)], encoding: .utf8) ?? "", radix: 16) {
                bytes.append(byte)
                index += 3
            } else {
                bytes.append(input[index])
                index += 1
            }
        }
        return Data(bytes)
    }
}

struct IMAPInlineImage: Equatable, Sendable {
    let section: String
    let contentID: String
    let mimeType: String
    let transferEncoding: String
    let size: Int
}

struct IMAPTextPart: Equatable, Sendable {
    let section: String
    let isHTML: Bool
    let transferEncoding: String
    let charset: String?
    let inlineImages: [IMAPInlineImage]
}

enum IMAPMIMEPartSelector {
    static func preferredTextPart(in parts: [IMAPTextPart], preferHTML: Bool = true) -> IMAPTextPart? {
        let preferred = parts.first(where: { $0.isHTML == preferHTML })
        return preferred ?? parts.first
    }
}

enum IMAPServerResponseParser {
    static func parseSearchUIDs(_ lines: [String], greaterThan lastUID: Int?) -> [Int] {
        let uids = parseSearchUIDs(lines)
        guard let lastUID else { return uids }
        return uids.filter { $0 > lastUID }
    }

    static func parseExistsCount(_ lines: [String]) -> Int? {
        for line in lines {
            let components = line.split(whereSeparator: \.isWhitespace)
            guard components.count >= 3,
                  components[0] == "*",
                  components[2].caseInsensitiveCompare("EXISTS") == .orderedSame,
                  let count = Int(components[1]) else { continue }
            return count
        }
        return nil
    }

    static func parseSearchUIDs(_ lines: [String]) -> [Int] {
        var seen = Set<Int>()
        return lines
            .filter { $0.uppercased().hasPrefix("* SEARCH") }
            .flatMap { $0.split(whereSeparator: \.isWhitespace).dropFirst(2) }
            .compactMap { Int($0) }
            .filter { seen.insert($0).inserted }
    }

    static func parseMailbox(_ line: String) -> MailMailbox? {
        let tokens = IMAPTokenizer(line).tokens
        guard tokens.count > 5, tokens[0] == .atom("*"), tokens[1] == .atom("LIST") else { return nil }
        var cursor = 2
        guard case .list(let rawAttributes)? = IMAPTokenizer.parseValue(tokens, cursor: &cursor),
              let delimiter = IMAPTokenizer.parseValue(tokens, cursor: &cursor),
              let mailbox = IMAPTokenizer.parseValue(tokens, cursor: &cursor),
              let path = mailbox.stringValue else { return nil }
        _ = delimiter
        let attributes = Set(rawAttributes.compactMap(\.stringValue))
        let normalizedPath = path.caseInsensitiveCompare("INBOX") == .orderedSame ? "INBOX" : path
        let displayPath = IMAPMailboxNameCodec.decode(normalizedPath)
        let name: String
        if attributes.contains(where: { $0.caseInsensitiveCompare("\\Inbox") == .orderedSame }) || normalizedPath == "INBOX" {
            name = "Inbox"
        } else if attributes.contains(where: { $0.caseInsensitiveCompare("\\Sent") == .orderedSame }) {
            name = "Sent"
        } else if attributes.contains(where: { $0.caseInsensitiveCompare("\\Drafts") == .orderedSame }) {
            name = "Drafts"
        } else if attributes.contains(where: { $0.caseInsensitiveCompare("\\Trash") == .orderedSame }) {
            name = "Trash"
        } else if attributes.contains(where: { $0.caseInsensitiveCompare("\\Junk") == .orderedSame }) {
            name = "Spam"
        } else if attributes.contains(where: { $0.caseInsensitiveCompare("\\All") == .orderedSame }) {
            name = "All Mail"
        } else if attributes.contains(where: { $0.caseInsensitiveCompare("\\Flagged") == .orderedSame }) {
            name = "Starred"
        } else if displayPath.hasPrefix("[Gmail]/") {
            name = String(displayPath.dropFirst("[Gmail]/".count))
        } else {
            name = displayPath.components(separatedBy: "/").last ?? displayPath
        }
        return MailMailbox(path: normalizedPath, name: name, attributes: attributes)
    }

    static func parseMessage(_ line: String, mailboxPath: String) -> MailMessage? {
        let tokens = IMAPTokenizer(line).tokens
        guard tokens.count > 4, tokens[0] == .atom("*"), tokens[2] == .atom("FETCH") else { return nil }
        var cursor = 4
        var uid: Int?
        var flags: [String] = []
        var internalDate: Date?
        var envelope: [IMAPValue]?

        while cursor < tokens.count, tokens[cursor] != .rightParen {
            guard case .atom(let key) = tokens[cursor] else { cursor += 1; continue }
            cursor += 1
            guard let value = IMAPTokenizer.parseValue(tokens, cursor: &cursor) else { break }
            switch key.uppercased() {
            case "UID":
                if case .atom(let number) = value { uid = Int(number) }
            case "FLAGS":
                if case .list(let items) = value { flags = items.compactMap(\.stringValue) }
            case "INTERNALDATE":
                if case .string(let date) = value { internalDate = parseDate(date) }
            case "ENVELOPE":
                if case .list(let items) = value { envelope = items }
            default: break
            }
        }
        guard let uid, let envelope, envelope.count >= 3 else { return nil }
        let subject = envelope[1].stringValue.flatMap(decodeHeader) ?? "(No Subject)"
        let from = addresses(envelope[2])
        let sentDate = envelope[0].stringValue.flatMap(parseDate) ?? internalDate
        return MailMessage(
            id: uid,
            sender: from.name.isEmpty ? from.email : from.name,
            senderEmail: from.email,
            time: sentDate.map(formatDate) ?? "",
            sortDate: sentDate,
            subject: subject,
            preview: "Open to read this message online.",
            body: "",
            bodyIsPartial: true,
            unread: !flags.contains(where: { $0.caseInsensitiveCompare("\\Seen") == .orderedSame }),
            flagged: flags.contains(where: { $0.caseInsensitiveCompare("\\Flagged") == .orderedSame }),
            isRemote: true,
            mailboxPath: mailboxPath,
            attachments: IMAPAttachmentParser.parse([line]),
            toRecipients: envelope.count > 5 ? addressList(envelope[5]) : [],
            ccRecipients: envelope.count > 6 ? addressList(envelope[6]) : [],
            bccRecipients: envelope.count > 7 ? addressList(envelope[7]) : [],
            structure: IMAPSession.structureHint(from: [line])
        )
    }

    /// Every usable address in an ENVELOPE address list. Group start/end markers (no mailbox or host) are skipped.
    fileprivate static func addressList(_ value: IMAPValue) -> [MailAddress] {
        guard case .list(let entries) = value else { return [] }
        return entries.compactMap { entry in
            guard case .list(let address) = entry, address.count >= 4 else { return nil }
            let mailbox = address[2].stringValue ?? ""
            let host = address[3].stringValue ?? ""
            guard !mailbox.isEmpty, !host.isEmpty else { return nil }
            let name = address[0].stringValue ?? ""
            return MailAddress(name: decodeHeader(name) ?? name, email: "\(mailbox)@\(host)")
        }
    }

    private static func addresses(_ value: IMAPValue) -> (name: String, email: String) {
        guard case .list(let addresses) = value,
              case .list(let address)? = addresses.first, address.count >= 4 else { return ("", "") }
        let name = address[0].stringValue ?? ""
        let mailbox = address[2].stringValue ?? ""
        let host = address[3].stringValue ?? ""
        return (decodeHeader(name) ?? name, [mailbox, host].filter { !$0.isEmpty }.joined(separator: "@"))
    }

    private static func parseDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "dd-MMM-yyyy HH:mm:ss Z"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }

    static func formatDate(_ date: Date) -> String {
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = .current
        if calendar.isDateInToday(date) {
            formatter.dateFormat = "h:mm a"
        } else if calendar.isDateInYesterday(date) {
            formatter.dateFormat = "'Yesterday,' h:mm a"
        } else if calendar.component(.year, from: date) < calendar.component(.year, from: Date()) {
            formatter.dateFormat = "MMM d, yyyy, h:mm a"
        } else {
            formatter.dateFormat = "MMM d, h:mm a"
        }
        return formatter.string(from: date)
    }

    static func decodeHeader(_ value: String) -> String? {
        let pattern = #"=\?([^?]+)\?([bBqQ])\?([^?]*)\?="#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return value }
        let nsValue = value as NSString
        let matches = regex.matches(in: value, range: NSRange(location: 0, length: nsValue.length))
        guard !matches.isEmpty else { return value }

        // RFC 2047 section 6.2: whitespace between adjacent encoded words is ignored, and a character may
        // be split across adjacent words of the same charset, so decode each run of words together.
        var output = ""
        var runCharset: String?
        var runBytes = Data()
        var runFallback = ""
        func flushRun() {
            guard let charset = runCharset else { return }
            let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            ))
            output += String(data: runBytes, encoding: encoding) ?? runFallback
            runCharset = nil
            runBytes = Data()
            runFallback = ""
        }

        var previousEnd = 0
        for match in matches {
            let gap = nsValue.substring(with: NSRange(location: previousEnd, length: match.range.location - previousEnd))
            previousEnd = NSMaxRange(match.range)
            let charset = nsValue.substring(with: match.range(at: 1))
            let transferEncoding = nsValue.substring(with: match.range(at: 2)).lowercased()
            let payload = nsValue.substring(with: match.range(at: 3))
            let bytes = transferEncoding == "b"
                ? Data(base64Encoded: payload)
                : decodeQuotedPrintable(payload.replacingOccurrences(of: "_", with: " "))

            // Check scalars, not Characters: a folded header's CRLF is a single Character.
            let gapIsOnlyWhitespace = gap.unicodeScalars.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }
            if let bytes, let current = runCharset, current.caseInsensitiveCompare(charset) == .orderedSame, gapIsOnlyWhitespace {
                runBytes.append(bytes)
                runFallback += payload
                continue
            }
            flushRun()
            output += gap
            if let bytes {
                runCharset = charset
                runBytes = bytes
                runFallback = payload
            } else {
                output += payload
            }
        }
        flushRun()
        output += nsValue.substring(from: previousEnd)
        return output
    }

    private static func decodeQuotedPrintable(_ value: String) -> Data? {
        var bytes: [UInt8] = []
        let input = Array(value.utf8)
        var index = 0
        while index < input.count {
            if input[index] == 61, index + 2 < input.count, input[index + 1] == 13, input[index + 2] == 10 {
                index += 3
            } else if input[index] == 61, index + 1 < input.count, input[index + 1] == 10 {
                index += 2
            } else if input[index] == 61, index + 2 < input.count,
                      let byte = UInt8(String(bytes: input[(index + 1)...(index + 2)], encoding: .utf8) ?? "", radix: 16) {
                bytes.append(byte)
                index += 3
            } else {
                bytes.append(input[index])
                index += 1
            }
        }
        return Data(bytes)
    }
}

private enum IMAPValue: Equatable {
    case atom(String)
    case string(String)
    case list([IMAPValue])
    case nilValue

    var stringValue: String? {
        switch self {
        case .atom(let value), .string(let value): value
        case .nilValue, .list: nil
        }
    }
}

private enum IMAPToken: Equatable {
    case atom(String)
    case string(String)
    case leftParen
    case rightParen
}

private struct IMAPTokenizer {
    let tokens: [IMAPToken]

    init(_ input: String) {
        let bytes = Array(input.utf8)
        var result: [IMAPToken] = []
        var index = 0
        while index < bytes.count {
            if bytes[index] == 32 || bytes[index] == 9 || bytes[index] == 10 || bytes[index] == 13 {
                index += 1
            } else if bytes[index] == 40 {
                result.append(.leftParen); index += 1
            } else if bytes[index] == 41 {
                result.append(.rightParen); index += 1
            } else if bytes[index] == 34 {
                index += 1
                var value: [UInt8] = []
                while index < bytes.count, bytes[index] != 34 {
                    if bytes[index] == 92, index + 1 < bytes.count { index += 1 }
                    value.append(bytes[index]); index += 1
                }
                if index < bytes.count { index += 1 }
                result.append(.string(String(decoding: value, as: UTF8.self)))
            } else {
                let start = index
                while index < bytes.count, ![32, 9, 10, 13, 40, 41].contains(bytes[index]) { index += 1 }
                result.append(.atom(String(decoding: bytes[start..<index], as: UTF8.self)))
            }
        }
        tokens = result
    }

    static func parseValue(_ tokens: [IMAPToken], cursor: inout Int) -> IMAPValue? {
        guard cursor < tokens.count else { return nil }
        let token = tokens[cursor]
        cursor += 1
        switch token {
        case .leftParen:
            var values: [IMAPValue] = []
            while cursor < tokens.count, tokens[cursor] != .rightParen {
                guard let value = parseValue(tokens, cursor: &cursor) else { break }
                values.append(value)
            }
            if cursor < tokens.count, tokens[cursor] == .rightParen { cursor += 1 }
            return .list(values)
        case .rightParen:
            return nil
        case .string(let value):
            return .string(value)
        case .atom(let value):
            return value.caseInsensitiveCompare("NIL") == .orderedSame ? .nilValue : .atom(value)
        }
    }
}

enum IMAPAttachmentParser {
    static func parse(_ lines: [String]) -> [MailAttachmentInfo] {
        guard let structure = bodyStructure(in: lines) else { return [] }
        var attachments: [MailAttachmentInfo] = []
        collectAttachments(in: structure, section: "", into: &attachments)
        return attachments
    }

    private static func bodyStructure(in lines: [String]) -> IMAPValue? {
        for line in lines {
            let tokens = IMAPTokenizer(line).tokens
            guard tokens.count > 4, tokens[0] == .atom("*"), tokens[2] == .atom("FETCH") else { continue }
            var cursor = 4
            while cursor < tokens.count, tokens[cursor] != .rightParen {
                guard case .atom(let key) = tokens[cursor] else { cursor += 1; continue }
                cursor += 1
                guard let value = IMAPTokenizer.parseValue(tokens, cursor: &cursor) else { break }
                if key.caseInsensitiveCompare("BODYSTRUCTURE") == .orderedSame { return value }
            }
        }
        return nil
    }

    private static func collectAttachments(in value: IMAPValue, section: String, into attachments: inout [MailAttachmentInfo]) {
        guard case .list(let values) = value, !values.isEmpty else { return }
        var children: [IMAPValue] = []
        for item in values {
            guard case .list = item else { break }
            children.append(item)
        }

        if !children.isEmpty {
            let multipartParameters = values.dropFirst(children.count + 1).first.map(parameterDictionary) ?? [:]
            let disposition = disposition(in: values.dropFirst(children.count + 1))
            let filename = disposition?.parameters["filename"] ?? multipartParameters["name"]
            if disposition?.type == "attachment" || filename != nil {
                let subtype = values.dropFirst(children.count).first?.stringValue?.lowercased() ?? "mixed"
                appendAttachment(
                    section: section,
                    filename: filename,
                    mimeType: "multipart/\(subtype)",
                    size: 0,
                    encoding: "binary",
                    to: &attachments
                )
                return
            }

            for (index, child) in children.enumerated() {
                let childSection = section.isEmpty ? String(index + 1) : "\(section).\(index + 1)"
                collectAttachments(in: child, section: childSection, into: &attachments)
            }
            return
        }

        guard values.count >= 7,
              let mediaType = values[0].stringValue?.lowercased(),
              let subtype = values[1].stringValue?.lowercased() else { return }
        let parameters = parameterDictionary(values[2])
        let disposition = disposition(in: values.dropFirst(7))
        let filename = disposition?.parameters["filename"] ?? parameters["name"]
        let contentID = values[3].stringValue
        let isExplicitAttachment = disposition?.type == "attachment"
        let isNamedAttachment = filename != nil && !(contentID != nil && disposition?.type == "inline")
        guard isExplicitAttachment || isNamedAttachment else { return }

        let size = values[6].stringValue.flatMap(Int.init) ?? 0
        appendAttachment(
            section: section.isEmpty ? "1" : section,
            filename: filename,
            mimeType: "\(mediaType)/\(subtype)",
            size: size,
            encoding: values[5].stringValue?.lowercased() ?? "7bit",
            to: &attachments
        )
    }

    private static func appendAttachment(
        section: String,
        filename: String?,
        mimeType: String,
        size: Int,
        encoding: String,
        to attachments: inout [MailAttachmentInfo]
    ) {
        guard !section.isEmpty else { return }
        let normalizedFilename = filename.flatMap(IMAPServerResponseParser.decodeHeader) ?? filename
        let safeFilename = normalizedFilename?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = "attachment-\(section.replacingOccurrences(of: ".", with: "-")).bin"
        attachments.append(MailAttachmentInfo(
            section: section,
            fileName: (safeFilename?.isEmpty == false ? safeFilename : nil) ?? fallbackName,
            mimeType: mimeType,
            encodedSize: max(0, size),
            transferEncoding: encoding
        ))
    }

    private static func disposition(in values: some Collection<IMAPValue>) -> (type: String, parameters: [String: String])? {
        for value in values {
            guard case .list(let items) = value,
                  let type = items.first?.stringValue?.lowercased(),
                  type == "attachment" || type == "inline" else { continue }
            return (type, items.dropFirst().first.map(parameterDictionary) ?? [:])
        }
        return nil
    }

    private static func parameterDictionary(_ value: IMAPValue) -> [String: String] {
        guard case .list(let items) = value else { return [:] }
        var result: [String: String] = [:]
        var index = 0
        while index + 1 < items.count {
            if let key = items[index].stringValue?.lowercased(), let value = items[index + 1].stringValue {
                result[key] = value
            }
            index += 2
        }
        return result
    }
}
