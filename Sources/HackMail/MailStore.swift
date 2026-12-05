import Foundation
import AppKit

@MainActor
final class MailStore: ObservableObject {
    @Published var accounts: [MailAccount] = []
    @Published var selectedAccount: String?
    @Published var mailboxes: [MailMailbox] = []
    @Published var selectedMailboxPath = "INBOX"
    @Published var selectedMessageID = -1
    /// The current serial stage of a mailbox load, shown while the list is loading.
    @Published var mailboxLoadProgress: MailboxLoadProgress?
    /// The current serial stage of a message-body load, shown in the reader.
    @Published var messageLoadProgress: MailboxLoadProgress?
    /// When the current message-body load began, for an elapsed-time readout.
    @Published var messageLoadStartedAt: Date?
    @Published var isPreparingPrint = false
    /// When the current mailbox load or search began, for an elapsed-time readout.
    @Published var loadStartedAt: Date?
    private var searchTask: Task<Void, Never>?
    @Published private(set) var multiSelectedMessageIDs: Set<Int> = []
    @Published private(set) var isMultiSelectionActive = false
    @Published private(set) var sortColumn: MessageSortColumn = .date
    @Published private(set) var sortDirection: MessageSortDirection = .descending
    @Published var searchText = ""
    @Published private(set) var activeSearchQuery: String?
    @Published private(set) var searchResultUIDs: [Int] = []
    @Published var searchError: String?
    @Published var isLoadingMoreSearchResults = false
    @Published var showSettings = false
    @Published var selectedContactsContainerIdentifier: String?
    @Published var languageToolEnabled = false
    @Published var languageToolBaseURL = PersonalDefaults.languageToolBaseURL
    @Published var languageToolLanguage = "en-US"
    @Published var inboxNotificationsEnabled = true
    @Published private(set) var inboxNotificationsAuthorized = false
    @Published private(set) var unreadInboxCounts: [String: Int] = [:]
    @Published var isComposing = false
    @Published var composeTitle = "New Message"
    @Published var composeTo = ""
    @Published var composeCc = ""
    @Published var composeBcc = ""
    @Published var composeShowsCcBcc = false
    @Published var composeSubject = ""
    @Published var composeBody = NSAttributedString(string: "")
    @Published var composeBodyWasTruncated = false
    @Published var quotedMessage: MailMessage?
    @Published var quotedPlainText = ""
    @Published var composeAttachments: [MailAttachment] = []
    @Published var isSendingMessage = false
    /// The current serial stage of a move, delete, spam, or archive, shown over the message list.
    @Published var actionProgress: MailboxLoadProgress?
    /// When the current remote action began, for an elapsed-time readout.
    @Published var actionStartedAt: Date?
    /// The current stage of an outgoing send, shown in the compose window.
    @Published var sendProgressText: String?
    /// When the current send began, for an elapsed-time readout.
    @Published var sendStartedAt: Date?
    /// Confirmation of the last successful send, shown in the main window until dismissed.
    @Published var sendConfirmation: String?
    @Published var isPreparingCompose = false
    @Published var composePreparationMessage = ""
    @Published var composePreparationError: String?
    @Published var messages: [MailMessage] = []
    @Published var accountStatuses: [String: String] = [:]
    @Published var accountErrors: [String: String] = [:]
    @Published var syncingAccount: String?
    @Published var activeError: String?
    @Published var pendingPermanentDelete: MailMessage?
    @Published var pendingMultiPermanentDelete: [MailMessage]?
    @Published private(set) var loadingMessageID: Int?
    @Published private(set) var activeAttachmentActionID: String?

    private let accountsKey = "configured-mail-accounts"
    private let contactsContainerKey = "contacts-container-identifier"
    private let languageToolEnabledKey = "language-tool-enabled-v2"
    private let languageToolBaseURLKey = "language-tool-base-url"
    private let languageToolLanguageKey = "language-tool-language"
    private let inboxNotificationsEnabledKey = "inbox-notifications-enabled"
    private let defaults: UserDefaults
    private var composePreparationID = UUID()
    private var searchRequestID = UUID()
    private var searchNextUIDOffset = 0
    private var selectionAnchorID: Int?
    private var messageBodyLoadID = UUID()
    private var messageBodyLoadTask: Task<FetchedMessageBody, Error>?
    private var messageBodyBeforeLoad: String?
    private var inboxMonitorTasks: [String: Task<Void, Never>] = [:]
    private var inboxMonitorIDs: [String: UUID] = [:]
    private var markingReadMessageKeys: Set<String> = []

    static let defaultLanguageToolBaseURL = PersonalDefaults.languageToolBaseURL

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selectedContactsContainerIdentifier = defaults.string(forKey: contactsContainerKey)
        languageToolEnabled = defaults.object(forKey: languageToolEnabledKey) as? Bool ?? false
        languageToolBaseURL = defaults.string(forKey: languageToolBaseURLKey) ?? Self.defaultLanguageToolBaseURL
        languageToolLanguage = defaults.string(forKey: languageToolLanguageKey) ?? "en-US"
        inboxNotificationsEnabled = defaults.object(forKey: inboxNotificationsEnabledKey) as? Bool ?? true
        if let data = defaults.data(forKey: accountsKey),
           let saved = try? JSONDecoder().decode([MailAccount].self, from: data), !saved.isEmpty {
            accounts = saved
        } else {
            accounts = PersonalDefaults.suggestedAddresses.map { MailAccount(email: $0) }
            persistAccounts()
        }
        selectedAccount = accounts.first?.email
        Self.registerSleepHandler()
    }

    /// Registered once per process: shared Gmail read connections do not survive sleep, so close them first
    /// instead of letting the next click wait on a dead socket.
    private static let sleepHandlerRegistration: Void = {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in
            Task { await GmailIMAPClient.closeReaderConnections() }
        }
    }()

    private static func registerSleepHandler() {
        _ = sleepHandlerRegistration
    }

    var filteredMessages: [MailMessage] {
        messages.enumerated().sorted { left, right in
            let order = Self.compare(left.element, right.element, by: sortColumn)
            if order == .orderedSame { return left.offset < right.offset }
            return sortDirection == .ascending ? order == .orderedAscending : order == .orderedDescending
        }.map(\.element)
    }

    func sortMessages(by column: MessageSortColumn) {
        guard syncingAccount == nil else { return }
        if sortColumn == column {
            sortDirection.toggle()
        } else {
            sortColumn = column
            sortDirection = column == .flagged || column == .date ? .descending : .ascending
        }
    }

    private static func compare(_ left: MailMessage, _ right: MailMessage, by column: MessageSortColumn) -> ComparisonResult {
        switch column {
        case .flagged:
            if left.flagged == right.flagged { return .orderedSame }
            return left.flagged ? .orderedDescending : .orderedAscending
        case .subject:
            return left.subject.localizedStandardCompare(right.subject)
        case .sender:
            return left.sender.localizedStandardCompare(right.sender)
        case .date:
            return (left.sortDate ?? .distantPast).compare(right.sortDate ?? .distantPast)
        }
    }

    var canLoadMoreSearchResults: Bool {
        activeSearchQuery != nil && searchNextUIDOffset < searchResultUIDs.count
    }

    var mailboxMessageCountLabel: String {
        if activeSearchQuery != nil {
            return "\(messages.count) of \(searchResultUIDs.count) matches"
        }
        return "\(messages.count) messages"
    }

    var selectedMessage: MailMessage? {
        // No implicit selection: nothing is selected (and no body is fetched) until the user picks a message.
        filteredMessages.first(where: { $0.id == selectedMessageID })
    }

    var selectedMessages: [MailMessage] {
        if isMultiSelectionActive {
            return filteredMessages.filter { multiSelectedMessageIDs.contains($0.id) }
        }
        return selectedMessage.map { [$0] } ?? []
    }

    var selectedMessagesAreAllFlagged: Bool {
        !selectedMessages.isEmpty && selectedMessages.allSatisfy(\.flagged)
    }

    var totalUnreadInboxCount: Int {
        unreadInboxCounts.values.reduce(0, +)
    }

    func isMessageSelected(_ messageID: Int) -> Bool {
        isMultiSelectionActive ? multiSelectedMessageIDs.contains(messageID) : selectedMessage?.id == messageID
    }

    func clearMultiSelection() {
        multiSelectedMessageIDs = []
        isMultiSelectionActive = false
        selectionAnchorID = selectedMessageID >= 0 ? selectedMessageID : nil
    }

    var selectedMailbox: MailMailbox? {
        mailboxes.first(where: { $0.path == selectedMailboxPath })
    }

    var favoriteMailboxes: [MailMailbox] {
        mailboxes.filter { mailbox in
            mailbox.isInbox || ["\\Flagged", "\\Drafts", "\\Sent"].contains(where: { flag in
                mailbox.attributes.contains(where: { $0.caseInsensitiveCompare(flag) == .orderedSame })
            })
        }
    }

    /// The parsed To, Cc, and Bcc lists, or nil if any non-empty field contains an invalid address.
    var composeRecipients: (to: [String], cc: [String], bcc: [String])? {
        guard let to = GmailSMTPClient.parseOptionalRecipients(composeTo),
              let cc = GmailSMTPClient.parseOptionalRecipients(composeCc),
              let bcc = GmailSMTPClient.parseOptionalRecipients(composeBcc) else { return nil }
        return (to, cc, bcc)
    }

    /// Distinct addresses across To, Cc, and Bcc.
    var composeRecipientCount: Int {
        guard let lists = composeRecipients else { return 0 }
        return SMTPMessageBuilder.envelopeRecipients(to: lists.to, cc: lists.cc, bcc: lists.bcc).count
    }

    func clearComposeRecipients() {
        composeTo = ""
        composeCc = ""
        composeBcc = ""
        composeShowsCcBcc = false
    }

    var canSendComposedMessage: Bool {
        guard let account = accounts.first(where: { $0.email == selectedAccount }) else { return false }
        return composeRecipientCount >= 1 && composeRecipientCount <= GmailSMTPClient.maximumRecipients &&
            !composeSubject.contains("\r") && !composeSubject.contains("\n") &&
            !isSendingMessage && !isPreparingCompose && hasPassword(for: account)
    }

    func beginNewMessage() {
        cancelQuotePreparation()
        composeTitle = "New Message"
        clearComposeRecipients()
        composeSubject = ""
        let signature = accounts.first(where: { $0.email == selectedAccount })?.signature ?? ""
        composeBody = MailSignatureFormatter.draftBody(for: signature)
        composeAttachments = []
        composeBodyWasTruncated = false
        quotedMessage = nil
        quotedPlainText = ""
        composePreparationError = nil
        isComposing = true
    }

    func beginReply() {
        guard let message = selectedMessage, !message.senderEmail.isEmpty else { return }
        composeTitle = "Reply"
        clearComposeRecipients()
        composeTo = message.senderEmail
        composeSubject = message.subject.lowercased().hasPrefix("re:") ? message.subject : "Re: \(message.subject)"
        composeAttachments = []
        quotedMessage = nil
        quotedPlainText = ""
        startPreparingQuote(for: message)
    }

    func beginReplyAll() {
        guard let message = selectedMessage, !message.senderEmail.isEmpty else { return }
        // Never address the user's own accounts, and list each address once (ignoring case).
        let ownAddresses = Set(accounts.map { $0.email.lowercased() })
        var seen = ownAddresses
        func uniqueOthers(_ addresses: [String]) -> [String] {
            addresses.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        }
        var toList = uniqueOthers([message.senderEmail] + message.toRecipients.map(\.email))
        let ccList = uniqueOthers(message.ccRecipients.map(\.email))
        // Replying to a message the user sent: there is no one else to address, so fall back to the sender.
        if toList.isEmpty && ccList.isEmpty { toList = [message.senderEmail] }
        composeTitle = "Reply All"
        clearComposeRecipients()
        composeTo = toList.joined(separator: ", ")
        composeCc = ccList.joined(separator: ", ")
        composeShowsCcBcc = !ccList.isEmpty
        composeSubject = message.subject.lowercased().hasPrefix("re:") ? message.subject : "Re: \(message.subject)"
        composeAttachments = []
        quotedMessage = nil
        quotedPlainText = ""
        startPreparingQuote(for: message)
    }

    func beginForward() {
        guard let message = selectedMessage else { return }
        composeTitle = "Forward"
        clearComposeRecipients()
        composeSubject = message.subject.lowercased().hasPrefix("fwd:") ? message.subject : "Fwd: \(message.subject)"
        composeAttachments = []
        quotedMessage = nil
        quotedPlainText = ""
        startPreparingQuote(for: message, includeAttachments: true)
    }

    func sendComposedMessage() async throws {
        guard let account = accounts.first(where: { $0.email == selectedAccount }) else {
            throw MailComposerError.noAccount
        }
        guard let password = try? KeychainStore.loadPassword(for: account.email) else {
            throw MailComposerError.missingPassword
        }
        guard let lists = composeRecipients,
              !SMTPMessageBuilder.envelopeRecipients(to: lists.to, cc: lists.cc, bcc: lists.bcc).isEmpty else {
            throw MailComposerError.invalidRecipients
        }
        guard !composeSubject.contains("\r"), !composeSubject.contains("\n") else {
            throw MailComposerError.invalidSubject
        }
        isSendingMessage = true
        sendStartedAt = Date()
        sendProgressText = "Preparing message…"
        sendConfirmation = nil
        defer {
            isSendingMessage = false
            sendProgressText = nil
            sendStartedAt = nil
        }
        let outgoingBody = try ComposeInlineImageProcessor.process(composeBody)
        let quote = quotedMessage
        let quotePlainText = quotedPlainText
        let isReply = composeTitle != "Forward"
        // Sanitizing a large quoted HTML message parses the whole DOM, so do it off the main actor.
        let (plainText, htmlDocument) = await Task.detached(priority: .userInitiated) {
            var plainText = outgoingBody.plainText
            var html = outgoingBody.html
            if let quote {
                let headerText: String
                if isReply {
                    headerText = "On \(quote.time), \(quote.sender) wrote:"
                } else {
                    headerText = "---------- Forwarded message ----------\nFrom: \(quote.sender) <\(quote.senderEmail)>\nDate: \(quote.time)\nSubject: \(quote.subject)"
                }
                let quotedHTML: String
                if quote.bodyIsHTML {
                    quotedHTML = EmailHTMLSanitizer.bodyFragment(
                        EmailHTMLSanitizer.forOutgoingMessage(quote.body, allowRemoteImages: quote.allowsRemoteImages)
                    )
                } else {
                    quotedHTML = "<pre>\(EmailHTMLSanitizer.escapeText(quotePlainText))</pre>"
                }
                plainText += "\n\n\(headerText)\n\(quotePlainText)"
                html += "<br><br><div>\(EmailHTMLSanitizer.escapeText(headerText))</div><blockquote style=\"border-left:2px solid #d4ccbd;margin-left:0;padding-left:14px\">\(quotedHTML)</blockquote>"
            }
            return (plainText, "<!doctype html><html><body>\(html)</body></html>")
        }.value
        let recipientCount = SMTPMessageBuilder.envelopeRecipients(to: lists.to, cc: lists.cc, bcc: lists.bcc).count
        try await GmailSMTPClient().send(
            from: account.email,
            fromName: account.fullName,
            password: password,
            to: lists.to,
            cc: lists.cc,
            bcc: lists.bcc,
            subject: composeSubject,
            body: OutgoingEmailBody(plainText: plainText, html: htmlDocument),
            attachments: composeAttachments,
            progress: { [weak self] text in
                Task { @MainActor in self?.sendProgressText = text }
            }
        )
        sendConfirmation = "Message sent to \(recipientCount) recipient\(recipientCount == 1 ? "" : "s")."
        clearComposeRecipients()
        composeSubject = ""
        composeAttachments = []
        composeBody = NSAttributedString(string: "")
        composeBodyWasTruncated = false
        quotedMessage = nil
        quotedPlainText = ""
        accountStatuses[account.email] = "Connected · Message sent"
    }

    func addAttachments(from urls: [URL]) async throws {
        let existingBytes = composeAttachments.reduce(0) { $0 + $1.byteCount }
        let maxBytes = Self.maximumAttachmentBytes
        let additions = try await Task.detached(priority: .userInitiated) {
            try AttachmentLoader.load(urls: urls, existingBytes: existingBytes, maxBytes: maxBytes)
        }.value
        composeAttachments.append(contentsOf: additions)
    }

    func removeAttachment(_ attachment: MailAttachment) {
        composeAttachments.removeAll { $0.id == attachment.id }
    }

    func discardComposition() {
        cancelQuotePreparation()
        composeTitle = "New Message"
        clearComposeRecipients()
        composeSubject = ""
        composeBody = NSAttributedString(string: "")
        composeBodyWasTruncated = false
        quotedMessage = nil
        quotedPlainText = ""
        composeAttachments = []
        isComposing = false
    }

    private func startPreparingQuote(for message: MailMessage, includeAttachments: Bool = false) {
        let preparationID = UUID()
        composePreparationID = preparationID
        composeBody = NSAttributedString(string: "")
        composeBodyWasTruncated = false
        composeAttachments = []
        isPreparingCompose = true
        isComposing = true
        composePreparationError = nil
        composePreparationMessage = "Preparing original message…"
        let accountEmail = selectedAccount
        Task { await prepareQuote(for: message, accountEmail: accountEmail, preparationID: preparationID, includeAttachments: includeAttachments) }
    }

    private func prepareQuote(for message: MailMessage, accountEmail: String?, preparationID: UUID, includeAttachments: Bool) async {
        var originalBody = message.body
        var isHTML = message.bodyIsHTML
        var sourceAttachments = message.attachments
        if message.isRemote && (message.bodyIsPartial || originalBody.isEmpty || message.bodyIsHTML) {
            guard let account = accounts.first(where: { $0.email == accountEmail }),
                  let password = try? KeychainStore.loadPassword(for: account.email) else {
                failQuotePreparation("Could not load the complete original message. Check the Gmail account and try again.", preparationID: preparationID)
                return
            }
            syncingAccount = account.email
            composePreparationMessage = "Loading the complete original message…"
            do {
                let body = try await GmailIMAPClient().fetchBody(
                    uid: message.id,
                    mailboxPath: message.mailboxPath,
                    email: account.email,
                    password: password,
                    full: true,
                    preferHTML: true,
                    structure: message.structure
                )
                syncingAccount = nil
                guard composePreparationID == preparationID else { return }
                originalBody = body.content
                isHTML = body.isHTML
                if !body.attachments.isEmpty { sourceAttachments = body.attachments }
                if selectedAccount == account.email, selectedMailboxPath == message.mailboxPath {
                    messages = messages.map { item in
                        guard item.id == message.id else { return item }
                        var updated = item
                        updated.body = body.content
                        updated.bodyIsHTML = body.isHTML
                        updated.bodyIsPartial = false
                        updated.bodyIsLoading = false
                        return updated
                    }
                }
            } catch {
                syncingAccount = nil
                failQuotePreparation("Could not load the complete original message: \(error.localizedDescription)", preparationID: preparationID)
                return
            }
        }

        var completeMessage = message
        completeMessage.body = originalBody
        completeMessage.bodyIsHTML = isHTML
        completeMessage.bodyIsPartial = false
        completeMessage.bodyIsLoading = false
        quotedMessage = completeMessage

        composePreparationMessage = "Preparing formatted quote…"
        let result = await Task.detached(priority: .userInitiated) {
            isHTML ? HTMLTextExtractor.extract(originalBody) : HTMLTextExtractor.limitPlainText(originalBody)
        }.value
        guard composePreparationID == preparationID else { return }

        // Forward is the explicit user action that authorizes fetching the original attachments. They land in
        // the draft's attachment list, where each can be removed before sending.
        var attachmentNotice: String?
        if includeAttachments, message.isRemote, !sourceAttachments.isEmpty {
            if let account = accounts.first(where: { $0.email == accountEmail }),
               let password = try? KeychainStore.loadPassword(for: account.email) {
                syncingAccount = account.email
                composePreparationMessage = "Fetching attachment 1 of \(sourceAttachments.count)…"
                do {
                    let forwarded = try await GmailIMAPClient().fetchAttachmentsForForward(
                        uid: message.id,
                        mailboxPath: message.mailboxPath,
                        attachments: sourceAttachments,
                        remainingBytes: Self.maximumAttachmentBytes,
                        email: account.email,
                        password: password,
                        progress: { [weak self] text in
                            Task { @MainActor in
                                guard let self, self.composePreparationID == preparationID else { return }
                                self.composePreparationMessage = text
                            }
                        }
                    )
                    syncingAccount = nil
                    guard composePreparationID == preparationID else { return }
                    composeAttachments = forwarded.attachments
                    if !forwarded.skipped.isEmpty {
                        let limit = ByteCountFormatter.string(fromByteCount: Int64(Self.maximumAttachmentBytes), countStyle: .file)
                        attachmentNotice = "Not attached (over the \(limit) total limit): \(forwarded.skipped.joined(separator: ", "))."
                    }
                } catch {
                    syncingAccount = nil
                    guard composePreparationID == preparationID else { return }
                    attachmentNotice = "Could not fetch the original attachments: \(error.localizedDescription)"
                }
            } else {
                attachmentNotice = "Could not fetch the original attachments. Check the Gmail account password."
            }
        }

        let signature = accounts.first(where: { $0.email == accountEmail })?.signature ?? ""
        composeBody = MailSignatureFormatter.draftBody(for: signature)
        quotedPlainText = result.text
        composeBodyWasTruncated = result.wasTruncated
        composePreparationError = attachmentNotice
        composePreparationMessage = ""
        isPreparingCompose = false
    }

    private func failQuotePreparation(_ message: String, preparationID: UUID) {
        guard composePreparationID == preparationID else { return }
        let signature = accounts.first(where: { $0.email == selectedAccount })?.signature ?? ""
        composeBody = MailSignatureFormatter.draftBody(for: signature)
        composePreparationError = message
        composePreparationMessage = ""
        isPreparingCompose = false
    }

    func cancelQuotePreparation() {
        composePreparationID = UUID()
        composePreparationMessage = ""
        composePreparationError = nil
        isPreparingCompose = false
    }

    private static let maximumAttachmentBytes = 18 * 1024 * 1024

    private static func escapeHTML(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        return "<html><body><pre>\(escaped)</pre></body></html>"
    }

    func saveAccount(email: String, fullName: String, signature: String = "", password: String?) throws {
        let normalizedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedName = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw MailAccountSaveError.invalidName
        }
        if let password, !password.isEmpty {
            try KeychainStore.save(password: password, for: normalizedEmail)
            accountStatuses[normalizedEmail] = nil
        }
        if let index = accounts.firstIndex(where: { $0.email.caseInsensitiveCompare(normalizedEmail) == .orderedSame }) {
            accounts[index].fullName = normalizedName
            accounts[index].signature = signature
        } else {
            guard let password, !password.isEmpty else { throw MailComposerError.missingPassword }
            accounts.append(MailAccount(email: normalizedEmail, fullName: normalizedName, signature: signature))
        }
        if selectedAccount != normalizedEmail {
            selectedAccount = normalizedEmail
            selectedMailboxPath = "INBOX"
            mailboxes = []
            messages = []
            selectedMessageID = -1
            searchText = ""
            resetSearchState()
        }
        persistAccounts()
        stopInboxMonitoring(for: normalizedEmail)
        Task {
            await startInboxMonitoring()
        }
    }

    func selectContactsContainer(_ identifier: String?) {
        selectedContactsContainerIdentifier = identifier
        if let identifier {
            defaults.set(identifier, forKey: contactsContainerKey)
        } else {
            defaults.removeObject(forKey: contactsContainerKey)
        }
    }

    func persistLanguageToolSettings() {
        defaults.set(languageToolEnabled, forKey: languageToolEnabledKey)
        defaults.set(languageToolBaseURL, forKey: languageToolBaseURLKey)
        defaults.set(languageToolLanguage, forKey: languageToolLanguageKey)
    }

    func setInboxNotificationsEnabled(_ enabled: Bool) {
        inboxNotificationsEnabled = enabled
        defaults.set(enabled, forKey: inboxNotificationsEnabledKey)
        if enabled {
            Task { await startInboxMonitoring() }
        }
    }

    func startInboxMonitoring() async {
        for account in accounts where hasPassword(for: account) {
            guard inboxMonitorTasks[account.email] == nil else { continue }
            let email = account.email
            let monitorID = UUID()
            inboxMonitorIDs[email] = monitorID
            inboxMonitorTasks[email] = Task { [weak self] in
                guard let self else { return }
                await self.monitorInbox(for: email)
                guard self.inboxMonitorIDs[email] == monitorID else { return }
                self.inboxMonitorIDs[email] = nil
                self.inboxMonitorTasks[email] = nil
            }
        }
        if inboxNotificationsEnabled, !inboxMonitorTasks.isEmpty {
            inboxNotificationsAuthorized = await InboxNotificationService.requestAuthorization()
        }
    }

    private func monitorInbox(for email: String) async {
        var knownMessageCount: Int?
        var knownLatestUID: Int?
        var hasInitialState = false
        var retryDelay: Double = 5
        while !Task.isCancelled {
            guard let account = accounts.first(where: { $0.email == email }),
                  let password = try? KeychainStore.loadPassword(for: account.email) else { return }
            do {
                if !hasInitialState {
                    let state = try await GmailIMAPClient().fetchInboxMonitorState(email: account.email, password: password)
                    guard !Task.isCancelled else { return }
                    knownMessageCount = state.messageCount
                    knownLatestUID = state.latestUID
                    setUnreadInboxCount(state.unreadCount, for: account.email)
                    hasInitialState = true
                }
                let update = try await GmailIMAPClient().waitForInboxChange(
                    email: account.email,
                    password: password,
                    knownMessageCount: knownMessageCount,
                    knownLatestUID: knownLatestUID
                )
                guard !Task.isCancelled else { return }
                knownMessageCount = update.messageCount
                knownLatestUID = update.newestUID ?? knownLatestUID
                setUnreadInboxCount(update.unreadCount, for: account.email)
                retryDelay = 5

                if update.hasNewMessages && inboxNotificationsEnabled && inboxNotificationsAuthorized {
                    let newMessageCount = max(1, update.newMessageCount)
                    await InboxNotificationService.postNewMail(
                        subjects: update.newSubjects,
                        additionalCount: max(0, newMessageCount - update.newSubjects.count)
                    )
                }
                let selectedMailboxIsInbox = selectedMailbox?.isInbox == true ||
                    selectedMailboxPath.caseInsensitiveCompare("INBOX") == .orderedSame
                if update.hasMailboxChange, selectedAccount == account.email, selectedMailboxIsInbox {
                    while syncingAccount != nil && !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                    guard !Task.isCancelled, selectedAccount == account.email,
                          selectedMailboxPath.caseInsensitiveCompare("INBOX") == .orderedSame else { continue }
                    await refreshMailbox(for: account)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(retryDelay))
                retryDelay = min(retryDelay * 2, 120)
            }
        }
    }

    private func stopInboxMonitoring(for email: String) {
        inboxMonitorIDs[email] = nil
        inboxMonitorTasks.removeValue(forKey: email)?.cancel()
    }

    private func setUnreadInboxCount(_ count: Int, for email: String) {
        unreadInboxCounts[email] = max(0, count)
        updateDockBadge()
    }

    private func updateDockBadge() {
        HackMailAppDelegate.updateDockBadge(unreadCount: totalUnreadInboxCount)
    }

    func removeAccount(_ account: MailAccount) {
        stopInboxMonitoring(for: account.email)
        Task { await GmailIMAPClient.closeReaderConnections() }
        unreadInboxCounts.removeValue(forKey: account.email)
        updateDockBadge()
        KeychainStore.delete(for: account.email)
        let wasSelected = selectedAccount == account.email
        accounts.removeAll { $0.id == account.id }
        if wasSelected {
            selectedAccount = accounts.first?.email
            selectedMailboxPath = "INBOX"
            mailboxes = []
            messages = []
            selectedMessageID = -1
            searchText = ""
            resetSearchState()
            if let nextAccount = accounts.first, hasPassword(for: nextAccount) {
                Task { await refreshMailbox(for: nextAccount) }
            }
        }
        persistAccounts()
    }

    func hasPassword(for account: MailAccount) -> Bool {
        KeychainStore.passwordExists(for: account.email)
    }

    func refreshMailbox(for account: MailAccount) async {
        if selectedAccount == account.email, let activeSearchQuery {
            await performFolderSearch(activeSearchQuery)
            return
        }
        clearMultiSelection()
        guard let password = try? KeychainStore.loadPassword(for: account.email) else {
            accountStatuses[account.email] = "Needs app password"
            accountErrors[account.email] = "Add a Google app password in Account Settings first."
            activeError = accountErrors[account.email]
            return
        }
        if selectedAccount != account.email {
            selectedAccount = account.email
            selectedMailboxPath = "INBOX"
            mailboxes = []
            messages = []
            selectedMessageID = -1
            searchText = ""
            resetSearchState()
        }
        let requestedPath = selectedMailboxPath
        syncingAccount = account.email
        accountStatuses[account.email] = "Connecting to Gmail…"
        accountErrors[account.email] = nil
        activeError = nil
        mailboxLoadProgress = nil
        loadStartedAt = Date()
        defer {
            syncingAccount = nil
            mailboxLoadProgress = nil
            loadStartedAt = nil
        }
        do {
            let client = GmailIMAPClient()
            let snapshot = try await client.fetchMailbox(
                email: account.email,
                password: password,
                path: requestedPath,
                progress: { [weak self] step in
                    Task { @MainActor in
                        // Ignore a late report that arrives after the load has finished.
                        guard let self, self.syncingAccount != nil else { return }
                        self.mailboxLoadProgress = step
                    }
                }
            )
            let previousSelection = selectedMessageID
            // A refresh (including one triggered by IMAP IDLE) must not re-fetch a body that is already
            // showing: carry the loaded body over so the reader does not blank and the app does not lock.
            let loadedSelection = messages.first {
                $0.id == previousSelection && $0.mailboxPath == requestedPath && !$0.body.isEmpty && !$0.bodyIsLoading
            }
            mailboxes = snapshot.mailboxes
            messages = snapshot.messages.map { item in
                guard let loaded = loadedSelection, item.id == loaded.id, item.mailboxPath == loaded.mailboxPath,
                      item.body.isEmpty else { return item }
                var kept = item
                kept.body = loaded.body
                kept.bodyIsHTML = loaded.bodyIsHTML
                kept.bodyIsPartial = loaded.bodyIsPartial
                kept.allowsRemoteImages = loaded.allowsRemoteImages
                kept.attachments = loaded.attachments
                return kept
            }
            // Keep the user's selection across a refresh if that message is still listed; never pick one for them.
            selectedMessageID = snapshot.messages.first(where: { $0.id == previousSelection })?.id ?? -1
            selectedAccount = account.email
            accountStatuses[account.email] = "Connected · \(selectedMailbox?.name ?? "mailbox") loaded"
            if let selected = messages.first(where: { $0.id == selectedMessageID }), selected.body.isEmpty {
                await loadBody(for: selected, accountEmail: account.email)
            }
        } catch {
            accountStatuses[account.email] = "Connection failed"
            accountErrors[account.email] = error.localizedDescription
            activeError = error.localizedDescription
        }
    }

    func selectMailbox(_ mailbox: MailMailbox) {
        selectedMailboxPath = mailbox.path
        searchText = ""
        resetSearchState()
        messages = []
        selectedMessageID = -1
        guard let account = accounts.first(where: { $0.email == selectedAccount }) else { return }
        Task { await refreshMailbox(for: account) }
    }

    func selectAccount(_ account: MailAccount) {
        guard selectedAccount != account.email else { return }
        selectedAccount = account.email
        selectedMailboxPath = "INBOX"
        mailboxes = []
        messages = []
        selectedMessageID = -1
        searchText = ""
        resetSearchState()
        Task { await refreshMailbox(for: account) }
    }

    func searchCurrentFolder() async {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            clearSearchAndReload()
            return
        }
        // Run the search as a stored task so the user can cancel it.
        let task = Task { await performFolderSearch(query) }
        searchTask = task
        await task.value
        if searchTask == task { searchTask = nil }
    }

    /// Cancels a running folder search, closes its IMAP connection, and returns to the normal folder view.
    func cancelSearch() {
        guard activeSearchQuery != nil, syncingAccount != nil else { return }
        searchTask?.cancel()
        searchTask = nil
        syncingAccount = nil
        mailboxLoadProgress = nil
        loadStartedAt = nil
        clearSearchAndReload()
    }

    func clearSearchAndReload() {
        searchText = ""
        resetSearchState()
        guard let account = accounts.first(where: { $0.email == selectedAccount }) else { return }
        Task { await refreshMailbox(for: account) }
    }

    func loadMoreSearchResults() async {
        guard canLoadMoreSearchResults, !isLoadingMoreSearchResults,
              let account = accounts.first(where: { $0.email == selectedAccount }),
              let password = try? KeychainStore.loadPassword(for: account.email) else { return }
        let mailboxPath = selectedMailboxPath
        let query = activeSearchQuery
        let requestID = searchRequestID
        let startIndex = searchNextUIDOffset
        let endIndex = min(startIndex + 30, searchResultUIDs.count)
        let nextUIDs = Array(searchResultUIDs[startIndex..<endIndex])
        isLoadingMoreSearchResults = true
        syncingAccount = account.email
        searchError = nil
        defer {
            isLoadingMoreSearchResults = false
            if searchRequestID == requestID { syncingAccount = nil }
        }

        do {
            let nextPage = try await GmailIMAPClient().fetchMessages(
                uids: nextUIDs,
                mailboxPath: mailboxPath,
                email: account.email,
                password: password
            )
            guard searchRequestID == requestID,
                  selectedAccount == account.email,
                  selectedMailboxPath == mailboxPath,
                  activeSearchQuery == query else { return }
            searchNextUIDOffset = endIndex
            let loadedUIDs = Set(messages.map(\.id))
            messages.append(contentsOf: nextPage.filter { !loadedUIDs.contains($0.id) })
        } catch {
            searchError = error.localizedDescription
        }
    }

    private func performFolderSearch(_ query: String) async {
        clearMultiSelection()
        guard let account = accounts.first(where: { $0.email == selectedAccount }) else {
            searchError = "Select a Gmail account before searching."
            return
        }
        guard let password = try? KeychainStore.loadPassword(for: account.email) else {
            searchError = "Add a Google app password in Account Settings before searching."
            return
        }

        let mailboxPath = selectedMailboxPath
        let requestID = UUID()
        searchRequestID = requestID
        activeSearchQuery = query
        searchResultUIDs = []
        searchNextUIDOffset = 0
        searchError = nil
        messages = []
        selectedMessageID = -1
        syncingAccount = account.email
        mailboxLoadProgress = nil
        loadStartedAt = Date()
        defer {
            if searchRequestID == requestID {
                syncingAccount = nil
                mailboxLoadProgress = nil
                loadStartedAt = nil
            }
        }

        do {
            let snapshot = try await GmailIMAPClient().searchMailbox(
                email: account.email,
                password: password,
                path: mailboxPath,
                query: query,
                progress: { [weak self] step in
                    Task { @MainActor in
                        // Ignore a late report from a search that was cancelled or already finished.
                        guard let self, self.searchRequestID == requestID, self.syncingAccount != nil else { return }
                        self.mailboxLoadProgress = step
                    }
                }
            )
            guard searchRequestID == requestID,
                  selectedAccount == account.email,
                  selectedMailboxPath == mailboxPath else { return }
            searchResultUIDs = snapshot.matchingUIDs
            searchNextUIDOffset = min(snapshot.matchingUIDs.count, 30)
            messages = snapshot.messages
            selectedMessageID = -1
        } catch {
            guard searchRequestID == requestID else { return }
            searchError = error.localizedDescription
        }
    }

    private func resetSearchState() {
        searchRequestID = UUID()
        activeSearchQuery = nil
        searchResultUIDs = []
        searchNextUIDOffset = 0
        searchError = nil
        isLoadingMoreSearchResults = false
        clearMultiSelection()
    }

    func loadBody(for message: MailMessage, accountEmail: String?) async {
        guard message.isRemote, let account = accounts.first(where: { $0.email == accountEmail }),
              let password = try? KeychainStore.loadPassword(for: account.email) else { return }
        guard loadingMessageID != message.id else { return }
        messageBodyLoadTask?.cancel()
        let requestID = UUID()
        messageBodyLoadID = requestID
        loadingMessageID = message.id
        messageBodyBeforeLoad = message.body
        messageLoadProgress = nil
        messageLoadStartedAt = Date()
        markBodyLoading(message.id, loading: true, replaceWithPlaceholder: true)
        syncingAccount = account.email
        defer {
            if messageBodyLoadID == requestID {
                messageBodyLoadTask = nil
                loadingMessageID = nil
                messageBodyBeforeLoad = nil
                messageLoadProgress = nil
                messageLoadStartedAt = nil
                if syncingAccount == account.email, actionStartedAt == nil { syncingAccount = nil }
            }
        }
        do {
            let loadTask = Task {
                try await GmailIMAPClient().fetchBody(
                    uid: message.id,
                    mailboxPath: message.mailboxPath,
                    email: account.email,
                    password: password,
                    structure: message.structure,
                    progress: { [weak self] step in
                        Task { @MainActor in
                            // Ignore a late report from a load that was cancelled or replaced.
                            guard let self, self.messageBodyLoadID == requestID else { return }
                            self.messageLoadProgress = step
                        }
                    }
                )
            }
            messageBodyLoadTask = loadTask
            let fetchedBody = try await loadTask.value
            guard messageBodyLoadID == requestID else { return }
            guard selectedAccount == account.email, selectedMailboxPath == message.mailboxPath else { return }
            messages = messages.map { item in
                guard item.id == message.id else { return item }
                var updated = item
                updated.body = fetchedBody.content
                updated.bodyIsHTML = fetchedBody.isHTML
                updated.bodyIsPartial = fetchedBody.isPartial
                updated.bodyIsLoading = false
                updated.allowsRemoteImages = false
                updated.attachments = fetchedBody.attachments
                return updated
            }
        } catch {
            guard messageBodyLoadID == requestID else { return }
            guard selectedAccount == account.email, selectedMailboxPath == message.mailboxPath else { return }
            accountErrors[account.email] = "Could not load message body: \(error.localizedDescription)"
            activeError = accountErrors[account.email]
            messages = messages.map { item in
                guard item.id == message.id else { return item }
                var updated = item
                updated.body = "Could not load this message. Check the account connection and try refreshing the Inbox."
                updated.bodyIsLoading = false
                return updated
            }
        }
    }

    func cancelCurrentMessageLoad() {
        guard let messageID = loadingMessageID else { return }
        // The Cancel button really aborts the request, so close the read connection (moving to another message
        // does not: it lets the in-flight request finish and keeps the connection warm).
        Task { await GmailIMAPClient.abortMessageReads() }
        let accountEmail = selectedAccount
        let previousBody = messageBodyBeforeLoad ?? ""
        messageBodyLoadID = UUID()
        messageBodyLoadTask?.cancel()
        messageBodyLoadTask = nil
        loadingMessageID = nil
        messageBodyBeforeLoad = nil
        messageLoadProgress = nil
        messageLoadStartedAt = nil
        if syncingAccount == accountEmail { syncingAccount = nil }
        messages = messages.map { item in
            guard item.id == messageID else { return item }
            var updated = item
            updated.body = previousBody
            updated.bodyIsLoading = false
            return updated
        }
    }

    var canPrintSelectedMessage: Bool {
        guard !isMultiSelectionActive, !isPreparingPrint, let message = selectedMessage else { return false }
        return !message.bodyIsLoading && (message.isRemote || !message.body.isEmpty)
    }

    /// Prints the selected message. A partially loaded body is fetched in full first, without turning on
    /// remote images or changing what the reader shows.
    func printSelectedMessage() {
        guard canPrintSelectedMessage, let message = selectedMessage else { return }
        let accountEmail = selectedAccount
        let mailboxName = selectedMailbox?.name
        Task { await printMessage(message, accountEmail: accountEmail, mailboxName: mailboxName) }
    }

    private func printMessage(_ message: MailMessage, accountEmail: String?, mailboxName: String?) async {
        isPreparingPrint = true
        defer { isPreparingPrint = false }
        var printable = message
        if message.isRemote, message.bodyIsPartial || message.body.isEmpty {
            guard let account = accounts.first(where: { $0.email == accountEmail }),
                  let password = try? KeychainStore.loadPassword(for: account.email) else {
                activeError = "Could not load the complete message to print. Check the Gmail account and try again."
                return
            }
            do {
                let body = try await GmailIMAPClient().fetchBody(
                    uid: message.id,
                    mailboxPath: message.mailboxPath,
                    email: account.email,
                    password: password,
                    full: true,
                    preferHTML: true,
                    structure: message.structure
                )
                printable.body = body.content
                printable.bodyIsHTML = body.isHTML
                printable.bodyIsPartial = false
                printable.attachments = body.attachments
            } catch {
                activeError = "Could not load the complete message to print: \(error.localizedDescription)"
                return
            }
        }
        MessagePrinter.shared.print(printable, mailboxName: mailboxName)
    }

    func loadFullMessage(_ message: MailMessage, accountEmail: String?) async {
        guard message.isRemote, let account = accounts.first(where: { $0.email == accountEmail }),
              let password = try? KeychainStore.loadPassword(for: account.email) else { return }
        if !message.bodyIsPartial {
            guard selectedAccount == account.email, selectedMailboxPath == message.mailboxPath else { return }
            if message.bodyIsHTML { setRemoteImagesAllowed(true, for: message.id) }
            return
        }
        messageBodyLoadTask?.cancel()
        let requestID = UUID()
        messageBodyLoadID = requestID
        loadingMessageID = message.id
        messageBodyBeforeLoad = message.body
        messageLoadProgress = nil
        messageLoadStartedAt = Date()
        markBodyLoading(message.id, loading: true, replaceWithPlaceholder: false)
        syncingAccount = account.email
        defer {
            if messageBodyLoadID == requestID {
                messageBodyLoadTask = nil
                loadingMessageID = nil
                messageBodyBeforeLoad = nil
                messageLoadProgress = nil
                messageLoadStartedAt = nil
                if syncingAccount == account.email, actionStartedAt == nil { syncingAccount = nil }
            }
        }
        do {
            let loadTask = Task {
                try await GmailIMAPClient().fetchBody(
                    uid: message.id,
                    mailboxPath: message.mailboxPath,
                    email: account.email,
                    password: password,
                    full: true,
                    structure: message.structure,
                    progress: { [weak self] step in
                        Task { @MainActor in
                            guard let self, self.messageBodyLoadID == requestID else { return }
                            self.messageLoadProgress = step
                        }
                    }
                )
            }
            messageBodyLoadTask = loadTask
            let fetchedBody = try await loadTask.value
            guard messageBodyLoadID == requestID else { return }
            guard selectedAccount == account.email, selectedMailboxPath == message.mailboxPath else { return }
            messages = messages.map { item in
                guard item.id == message.id else { return item }
                var updated = item
                updated.body = fetchedBody.content
                updated.bodyIsHTML = fetchedBody.isHTML
                updated.bodyIsPartial = false
                updated.bodyIsLoading = false
                updated.allowsRemoteImages = fetchedBody.isHTML
                updated.attachments = fetchedBody.attachments
                return updated
            }
        } catch {
            guard messageBodyLoadID == requestID else { return }
            guard selectedAccount == account.email, selectedMailboxPath == message.mailboxPath else { return }
            accountErrors[account.email] = "Could not load the full message: \(error.localizedDescription)"
            activeError = accountErrors[account.email]
            markBodyLoading(message.id, loading: false, replaceWithPlaceholder: false)
        }
    }

    private func markBodyLoading(_ messageID: Int, loading: Bool, replaceWithPlaceholder: Bool) {
        messages = messages.map { item in
            guard item.id == messageID else { return item }
            var updated = item
            updated.bodyIsLoading = loading
            if replaceWithPlaceholder && loading { updated.body = "Loading message from Gmail…" }
            return updated
        }
    }

    private func setRemoteImagesAllowed(_ allowed: Bool, for messageID: Int) {
        messages = messages.map { item in
            guard item.id == messageID else { return item }
            var updated = item
            updated.allowsRemoteImages = allowed
            return updated
        }
    }

    func blockRemoteImages(for message: MailMessage) {
        setRemoteImagesAllowed(false, for: message.id)
    }

    func attachmentSaveKey(_ attachment: MailAttachmentInfo, message: MailMessage) -> String {
        "\(message.mailboxPath)|\(message.id)|\(attachment.section)"
    }

    func saveAttachment(_ attachment: MailAttachmentInfo, from message: MailMessage) {
        guard let (account, password) = attachmentCredentials(attachment, from: message) else { return }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.safeAttachmentFileName(attachment.fileName)
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            guard response == .OK, let destination = panel.url else { return }
            Task { @MainActor [weak self] in
                await self?.downloadAndSaveAttachment(
                    attachment,
                    from: message,
                    account: account,
                    password: password,
                    to: destination
                )
            }
        }
    }

    func openAttachment(_ attachment: MailAttachmentInfo, from message: MailMessage) {
        guard let (account, password) = attachmentCredentials(attachment, from: message) else { return }
        Task {
            await downloadAndOpenAttachment(attachment, from: message, account: account, password: password)
        }
    }

    private func attachmentCredentials(
        _ attachment: MailAttachmentInfo,
        from message: MailMessage
    ) -> (MailAccount, String)? {
        guard message.isRemote,
              message.attachments.contains(where: { $0.id == attachment.id }),
              let account = accounts.first(where: { $0.email == selectedAccount }),
              let password = try? KeychainStore.loadPassword(for: account.email) else { return nil }
        return (account, password)
    }

    private func downloadAndSaveAttachment(
        _ attachment: MailAttachmentInfo,
        from message: MailMessage,
        account: MailAccount,
        password: String,
        to destination: URL
    ) async {
        let key = attachmentSaveKey(attachment, message: message)
        guard activeAttachmentActionID == nil else { return }
        activeAttachmentActionID = key
        defer { activeAttachmentActionID = nil }

        do {
            let data = try await GmailIMAPClient().fetchAttachment(
                uid: message.id,
                mailboxPath: message.mailboxPath,
                attachment: attachment,
                email: account.email,
                password: password
            )
            try data.write(to: destination, options: .atomic)
        } catch {
            activeError = "Could not save \(attachment.fileName): \(error.localizedDescription)"
        }
    }

    private func downloadAndOpenAttachment(
        _ attachment: MailAttachmentInfo,
        from message: MailMessage,
        account: MailAccount,
        password: String
    ) async {
        let key = attachmentSaveKey(attachment, message: message)
        guard activeAttachmentActionID == nil else { return }
        activeAttachmentActionID = key
        defer { activeAttachmentActionID = nil }

        do {
            let data = try await GmailIMAPClient().fetchAttachment(
                uid: message.id,
                mailboxPath: message.mailboxPath,
                attachment: attachment,
                email: account.email,
                password: password
            )
            let url = try OpenedAttachmentFiles.write(data, fileName: Self.safeAttachmentFileName(attachment.fileName))
            guard NSWorkspace.shared.open(url) else {
                try? FileManager.default.removeItem(at: url)
                throw MailAttachmentOpenError.noHandler
            }
        } catch {
            activeError = "Could not open \(attachment.fileName): \(error.localizedDescription)"
        }
    }

    private static func safeAttachmentFileName(_ value: String) -> String {
        let baseName = URL(fileURLWithPath: value).lastPathComponent
        let sanitized = baseName.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) || scalar == "/" || scalar == "\\" ? "_" : String(scalar)
        }.joined()
        return sanitized.isEmpty || sanitized == "." || sanitized == ".." ? "attachment.bin" : sanitized
    }

    func select(_ message: MailMessage) {
        clearMultiSelection()
        selectionAnchorID = message.id
        focusMessage(message)
    }

    func select(
        _ message: MailMessage,
        command: Bool,
        shift: Bool,
        visibleMessages: [MailMessage]
    ) {
        if shift {
            isMultiSelectionActive = true
            let anchorID = selectionAnchorID ?? selectedMessageID
            if let anchorIndex = visibleMessages.firstIndex(where: { $0.id == anchorID }),
               let clickedIndex = visibleMessages.firstIndex(where: { $0.id == message.id }) {
                let lower = min(anchorIndex, clickedIndex)
                let upper = max(anchorIndex, clickedIndex)
                multiSelectedMessageIDs = Set(visibleMessages[lower...upper].map(\.id))
            } else {
                multiSelectedMessageIDs = [message.id]
                selectionAnchorID = message.id
            }
        } else if command {
            if !isMultiSelectionActive {
                isMultiSelectionActive = true
                multiSelectedMessageIDs = selectedMessageID >= 0 ? [selectedMessageID] : []
            }
            if multiSelectedMessageIDs.contains(message.id) {
                multiSelectedMessageIDs.remove(message.id)
            } else {
                multiSelectedMessageIDs.insert(message.id)
            }
            if selectionAnchorID == nil { selectionAnchorID = selectedMessageID >= 0 ? selectedMessageID : message.id }
        } else {
            multiSelectedMessageIDs = []
            isMultiSelectionActive = false
            selectionAnchorID = message.id
        }
        // Shift/Command clicks build a group for a bulk action: do not fetch or mark-as-read the clicked message,
        // and leave the focused (anchor) message as it is. Only a plain click reads a message.
        if !isMultiSelectionActive {
            focusMessage(message)
        }
    }

    private func focusMessage(_ message: MailMessage) {
        selectedMessageID = message.id
        if !message.isRemote {
            messages = messages.map { item in
                guard item.id == message.id else { return item }
                var updated = item
                updated.unread = false
                return updated
            }
        }
        // Start the body load first so it takes the shared Gmail connection ahead of the mark-as-read request.
        if message.isRemote && message.body.isEmpty {
            let accountEmail = selectedAccount
            Task { await loadBody(for: message, accountEmail: accountEmail) }
        }
        if message.isRemote && message.unread {
            markRemoteMessageAsRead(message, accountEmail: selectedAccount)
        }
    }

    private func markRemoteMessageAsRead(_ message: MailMessage, accountEmail: String?) {
        guard message.isRemote,
              let account = accounts.first(where: { $0.email == accountEmail }),
              let password = try? KeychainStore.loadPassword(for: account.email) else { return }

        let key = "\(account.email.lowercased())|\(message.mailboxPath)|\(message.id)"
        guard markingReadMessageKeys.insert(key).inserted else { return }

        Task {
            defer { markingReadMessageKeys.remove(key) }
            // The body the user is waiting for goes first: let an in-flight body load use the shared Gmail
            // connection (which may still be logging in) before marking the message read.
            if let pendingBodyLoad = messageBodyLoadTask { _ = try? await pendingBodyLoad.value }
            do {
                let unreadCount = try await GmailIMAPClient().markAsReadAndFetchUnreadCount(
                    uid: message.id,
                    mailboxPath: message.mailboxPath,
                    email: account.email,
                    password: password
                )

                if selectedAccount == account.email, selectedMailboxPath == message.mailboxPath {
                    messages = messages.map { item in
                        guard item.id == message.id, item.mailboxPath == message.mailboxPath else { return item }
                        var updated = item
                        updated.unread = false
                        return updated
                    }
                }

                if let unreadCount {
                    setUnreadInboxCount(unreadCount, for: account.email)
                }
            } catch {
                guard selectedAccount == account.email, selectedMailboxPath == message.mailboxPath else { return }
                let detail = "Could not mark message as read: \(error.localizedDescription)"
                accountErrors[account.email] = detail
                activeError = detail
            }
        }
    }

    func moveSelection(by offset: Int) {
        guard syncingAccount == nil else { return }
        let visibleMessages = filteredMessages
        guard !visibleMessages.isEmpty, offset != 0 else { return }
        let currentIndex = visibleMessages.firstIndex(where: { $0.id == selectedMessageID })
        let origin = currentIndex ?? (offset > 0 ? -1 : visibleMessages.count)
        let nextIndex = min(max(origin + offset, 0), visibleMessages.count - 1)
        select(visibleMessages[nextIndex])
    }

    func toggleFlag(_ message: MailMessage) {
        if message.isRemote {
            let accountEmail = selectedAccount
            Task { await performRemoteAction(.star(!message.flagged), message: message, accountEmail: accountEmail) }
            return
        }
        messages = messages.map { item in
            guard item.id == message.id else { return item }
            var updated = item
            updated.flagged.toggle()
            return updated
        }
    }

    func archiveSelected() {
        guard let message = selectedMessage, message.isRemote else { return }
        let accountEmail = selectedAccount
        Task { await performRemoteAction(.archive, message: message, accountEmail: accountEmail) }
    }

    func moveSelected(to mailbox: MailMailbox) {
        guard let message = selectedMessage, message.isRemote else { return }
        let accountEmail = selectedAccount
        Task { await performRemoteAction(.move(mailbox.path), message: message, accountEmail: accountEmail) }
    }

    /// The destination for the spam toggle: Spam from anywhere else, Inbox when already in Spam.
    private var spamToggleDestination: (path: String, isSpam: Bool)? {
        if selectedMailbox?.isSpam == true {
            guard let inbox = mailboxes.first(where: { $0.isInbox }) else { return nil }
            return (inbox.path, false)
        }
        guard let spam = mailboxes.first(where: { $0.isSpam }) else { return nil }
        return (spam.path, true)
    }

    var canToggleSpam: Bool { spamToggleDestination != nil }

    func toggleSpamSelected() {
        guard let message = selectedMessage, message.isRemote, let target = spamToggleDestination else { return }
        let accountEmail = selectedAccount
        Task { await performRemoteAction(.spam(destination: target.path, isSpam: target.isSpam), message: message, accountEmail: accountEmail) }
    }

    func toggleSpamSelectedMessages() {
        guard isMultiSelectionActive, let target = spamToggleDestination else { return }
        Task { await performBulkRemoteAction(.spam(destination: target.path, isSpam: target.isSpam), messages: selectedMessages) }
    }

    func deleteSelected() {
        guard let message = selectedMessage, message.isRemote else { return }
        let currentMailboxIsTrash = selectedMailbox?.isTrash ?? false
        if currentMailboxIsTrash {
            pendingPermanentDelete = message
            return
        }
        let trashPath = mailboxes.first(where: { $0.isTrash })?.path
        let accountEmail = selectedAccount
        Task { await performRemoteAction(.delete(isTrash: false, trashPath: trashPath), message: message, accountEmail: accountEmail) }
    }

    func archiveSelectedMessages() {
        guard isMultiSelectionActive else { return }
        Task { await performBulkRemoteAction(.archive, messages: selectedMessages) }
    }

    func toggleFlagSelectedMessages() {
        guard isMultiSelectionActive else { return }
        let messagesToUpdate = selectedMessages
        guard !messagesToUpdate.isEmpty, messagesToUpdate.allSatisfy(\.isRemote) else { return }
        Task {
            await performBulkRemoteAction(.star(!messagesToUpdate.allSatisfy(\.flagged)), messages: messagesToUpdate)
        }
    }

    func moveSelectedMessages(to mailbox: MailMailbox) {
        guard isMultiSelectionActive else { return }
        Task { await performBulkRemoteAction(.move(mailbox.path), messages: selectedMessages) }
    }

    func deleteSelectedMessages() {
        guard isMultiSelectionActive else { return }
        let messagesToDelete = selectedMessages
        guard !messagesToDelete.isEmpty else { return }
        if selectedMailbox?.isTrash == true {
            pendingMultiPermanentDelete = messagesToDelete
            return
        }
        let trashPath = mailboxes.first(where: { $0.isTrash })?.path
        Task { await performBulkRemoteAction(.delete(isTrash: false, trashPath: trashPath), messages: messagesToDelete) }
    }

    func confirmPermanentDelete() {
        guard let message = pendingPermanentDelete else { return }
        let accountEmail = selectedAccount
        pendingPermanentDelete = nil
        Task { await performRemoteAction(.delete(isTrash: true, trashPath: nil), message: message, accountEmail: accountEmail) }
    }

    func confirmMultiPermanentDelete() {
        guard let messagesToDelete = pendingMultiPermanentDelete, !messagesToDelete.isEmpty else { return }
        pendingMultiPermanentDelete = nil
        Task { await performBulkRemoteAction(.delete(isTrash: true, trashPath: nil), messages: messagesToDelete) }
    }

    func cancelPermanentDelete() {
        pendingPermanentDelete = nil
        pendingMultiPermanentDelete = nil
    }

    private func actionLabel(for action: RemoteAction, count: Int) -> String {
        let noun = count == 1 ? "the message" : "\(count) messages"
        switch action {
        case .archive: return "Archiving \(noun)…"
        case .star: return "Updating \(noun)…"
        case .move: return "Moving \(noun)…"
        case .spam(_, let isSpam): return isSpam ? "Marking \(noun) as spam…" : "Moving \(noun) back to the Inbox…"
        case .delete(let isTrash, _): return isTrash ? "Permanently deleting \(noun)…" : "Moving \(noun) to Trash…"
        }
    }

    private func beginActionProgress() {
        actionProgress = .connecting
        actionStartedAt = Date()
    }

    private func endActionProgress() {
        actionProgress = nil
        actionStartedAt = nil
    }

    private var actionProgressHandler: @Sendable (MailboxLoadProgress) -> Void {
        { [weak self] step in
            Task { @MainActor in
                // Ignore a late report that arrives after the action has finished.
                guard let self, self.actionStartedAt != nil else { return }
                self.actionProgress = step
            }
        }
    }

    private enum RemoteAction {
        case archive
        case star(Bool)
        case move(String)
        case spam(destination: String, isSpam: Bool)
        case delete(isTrash: Bool, trashPath: String?)
    }

    private enum BulkRemoteAction {
        case archive
        case star(Bool)
        case move(String)
        case spam(destination: String, isSpam: Bool)
        case delete(isTrash: Bool, trashPath: String?)

        var asSingle: RemoteAction {
            switch self {
            case .archive: .archive
            case .star(let value): .star(value)
            case .move(let path): .move(path)
            case .spam(let destination, let isSpam): .spam(destination: destination, isSpam: isSpam)
            case .delete(let isTrash, let trashPath): .delete(isTrash: isTrash, trashPath: trashPath)
            }
        }
    }

    private func performBulkRemoteAction(_ action: BulkRemoteAction, messages messagesToActOn: [MailMessage]) async {
        guard !messagesToActOn.isEmpty,
              messagesToActOn.allSatisfy({ $0.isRemote && $0.mailboxPath == selectedMailboxPath }),
              let account = accounts.first(where: { $0.email == selectedAccount }),
              let password = try? KeychainStore.loadPassword(for: account.email) else { return }

        let sourceMailbox = selectedMailboxPath
        let messageIDs = Set(messagesToActOn.map(\.id))
        let uids = Array(messageIDs)
        syncingAccount = account.email
        accountErrors[account.email] = nil
        activeError = nil
        let label = actionLabel(for: action.asSingle, count: uids.count)
        let progress = actionProgressHandler
        if case .star = action {} else { beginActionProgress() }
        defer {
            syncingAccount = nil
            endActionProgress()
        }

        do {
            let client = GmailIMAPClient()
            switch action {
            case .archive:
                try await client.archive(uids: uids, mailboxPath: sourceMailbox, email: account.email, password: password, label: label, progress: progress)
            case .star(let shouldStar):
                try await client.setStarred(uids: uids, mailboxPath: sourceMailbox, starred: shouldStar, email: account.email, password: password)
            case .move(let destination), .spam(let destination, _):
                try await client.move(uids: uids, from: sourceMailbox, to: destination, email: account.email, password: password, label: label, progress: progress)
            case .delete(let isTrash, let trashPath):
                try await client.delete(uids: uids, mailboxPath: sourceMailbox, isTrash: isTrash, trashPath: trashPath, email: account.email, password: password, label: label, progress: progress)
            }

            guard selectedAccount == account.email, selectedMailboxPath == sourceMailbox else { return }
            let shouldRemoveFromCurrentMailbox: Bool
            let status: String
            switch action {
            case .archive:
                shouldRemoveFromCurrentMailbox = selectedMailbox?.isInbox == true
                status = "Connected · \(messagesToActOn.count) messages archived"
            case .star(let shouldStar):
                shouldRemoveFromCurrentMailbox = selectedMailbox?.attributes.contains(where: {
                    $0.caseInsensitiveCompare("\\Flagged") == .orderedSame
                }) == true && !shouldStar
                status = shouldStar
                    ? "Connected · \(messagesToActOn.count) messages flagged"
                    : "Connected · \(messagesToActOn.count) messages unflagged"
            case .move:
                shouldRemoveFromCurrentMailbox = true
                status = "Connected · \(messagesToActOn.count) messages moved"
            case .spam(_, let isSpam):
                shouldRemoveFromCurrentMailbox = true
                status = isSpam
                    ? "Connected · \(messagesToActOn.count) messages marked as spam"
                    : "Connected · \(messagesToActOn.count) messages moved to Inbox (not spam)"
            case .delete(let isTrash, _):
                shouldRemoveFromCurrentMailbox = true
                status = isTrash
                    ? "Connected · \(messagesToActOn.count) messages permanently deleted"
                    : "Connected · \(messagesToActOn.count) messages moved to Trash"
            }
            if shouldRemoveFromCurrentMailbox {
                removeFromCurrentMailbox(messageIDs, account: account)
            } else if case .star(let shouldStar) = action {
                messages = messages.map { item in
                    guard messageIDs.contains(item.id) else { return item }
                    var updated = item
                    updated.flagged = shouldStar
                    return updated
                }
            }
            clearMultiSelection()
            accountStatuses[account.email] = status
        } catch {
            accountErrors[account.email] = error.localizedDescription
            activeError = error.localizedDescription
        }
    }

    private func performRemoteAction(_ action: RemoteAction, message: MailMessage, accountEmail: String?) async {
        guard let account = accounts.first(where: { $0.email == accountEmail }),
              let password = try? KeychainStore.loadPassword(for: account.email) else { return }
        syncingAccount = account.email
        accountErrors[account.email] = nil
        activeError = nil
        let label = actionLabel(for: action, count: 1)
        let progress = actionProgressHandler
        if case .star = action {} else { beginActionProgress() }
        defer {
            syncingAccount = nil
            endActionProgress()
        }
        let client = GmailIMAPClient()
        do {
            switch action {
            case .archive:
                try await client.archive(uid: message.id, mailboxPath: message.mailboxPath, email: account.email, password: password, label: label, progress: progress)
                if selectedMailbox?.isInbox == true {
                    removeFromCurrentMailbox(message.id, account: account)
                }
                accountStatuses[account.email] = "Connected · Message archived"
            case .star(let shouldStar):
                try await client.setStarred(uid: message.id, mailboxPath: message.mailboxPath, starred: shouldStar, email: account.email, password: password)
                messages = messages.map { item in
                    guard item.id == message.id else { return item }
                    var updated = item
                    updated.flagged = shouldStar
                    return updated
                }
                let isStarredMailbox = selectedMailbox?.attributes.contains(where: {
                    $0.caseInsensitiveCompare("\\Flagged") == .orderedSame
                }) == true
                if isStarredMailbox && !shouldStar {
                    removeFromCurrentMailbox(message.id, account: account)
                }
                accountStatuses[account.email] = "Connected · Star updated"
            case .move(let destination):
                try await client.move(uid: message.id, from: message.mailboxPath, to: destination, email: account.email, password: password, label: label, progress: progress)
                removeFromCurrentMailbox(message.id, account: account)
                accountStatuses[account.email] = "Connected · Message moved"
            case .spam(let destination, let isSpam):
                try await client.move(uid: message.id, from: message.mailboxPath, to: destination, email: account.email, password: password, label: label, progress: progress)
                removeFromCurrentMailbox(message.id, account: account)
                accountStatuses[account.email] = isSpam ? "Connected · Message marked as spam" : "Connected · Message moved to Inbox (not spam)"
            case .delete(let isTrash, let trashPath):
                try await client.delete(uid: message.id, mailboxPath: message.mailboxPath, isTrash: isTrash, trashPath: trashPath, email: account.email, password: password, label: label, progress: progress)
                removeFromCurrentMailbox(message.id, account: account)
                accountStatuses[account.email] = isTrash ? "Connected · Message permanently deleted" : "Connected · Message moved to Trash"
            }
        } catch {
            accountErrors[account.email] = error.localizedDescription
            activeError = error.localizedDescription
        }
    }

    private func removeFromCurrentMailbox(_ messageID: Int, account: MailAccount) {
        removeFromCurrentMailbox([messageID], account: account)
    }

    private func removeFromCurrentMailbox(_ messageIDs: Set<Int>, account: MailAccount) {
        let selectedMessageWasRemoved = messageIDs.contains(selectedMessageID)
        messages.removeAll { messageIDs.contains($0.id) }
        if activeSearchQuery != nil {
            let loadedRemovedCount = searchResultUIDs.prefix(searchNextUIDOffset).filter { messageIDs.contains($0) }.count
            searchResultUIDs.removeAll { messageIDs.contains($0) }
            searchNextUIDOffset = max(0, searchNextUIDOffset - loadedRemovedCount)
        }
        multiSelectedMessageIDs.subtract(messageIDs)
        if multiSelectedMessageIDs.isEmpty { isMultiSelectionActive = false }
        guard selectedMessageWasRemoved else { return }
        selectedMessageID = -1
    }

    private func persistAccounts() {
        guard let data = try? JSONEncoder().encode(accounts) else { return }
        defaults.set(data, forKey: accountsKey)
    }
}

private enum MailAttachmentOpenError: LocalizedError {
    case noHandler

    var errorDescription: String? {
        "macOS could not find an app to open this attachment. Use Save to choose a location instead."
    }
}

private enum MailComposerError: LocalizedError {
    case noAccount
    case missingPassword
    case invalidRecipients
    case invalidSubject

    var errorDescription: String? {
        switch self {
        case .noAccount: "Select a Gmail account before sending."
        case .missingPassword: "Add this account's Google app password in Settings before sending."
        case .invalidRecipients: "Enter at least one valid email address in To, Cc, or Bcc, separated by commas."
        case .invalidSubject: "The subject cannot contain line breaks."
        }
    }
}

private enum MailAccountSaveError: LocalizedError {
    case invalidName

    var errorDescription: String? {
        "The full name cannot contain line breaks or control characters."
    }
}
