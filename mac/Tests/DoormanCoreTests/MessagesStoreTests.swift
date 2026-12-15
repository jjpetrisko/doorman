import Foundation
import Testing
import Synchronization

@testable import DoormanCore

/// A synthetic chat.db with the columns Doorman reads, built with the system sqlite3.
private func makeChatDB(_ inserts: String) throws -> String {
    let path = FileManager.default.temporaryDirectory.appending(path: "chat-\(UUID().uuidString).db").path
    let schema = """
        CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, display_name TEXT);
        CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
        CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB,
            handle_id INTEGER, is_from_me INTEGER, is_sent INTEGER DEFAULT 1, error INTEGER DEFAULT 0, date INTEGER, date_edited INTEGER DEFAULT 0,
            associated_message_type INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0);
        CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER);
        CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
        PRAGMA journal_mode=WAL;
        """
    try makeSQLite(at: path, schema + inserts)
    return path
}

/// 2026-12-01 00:00 UTC in Apple nanoseconds, plus `minutes`.
private func at(_ minutes: Int64) -> Int64 { 786_240_000_000_000_000 + minutes * 60_000_000_000 }

private func insertMessage(
    _ id: Int, chat: Int, text: String, from handle: Int?, minutes: Int64,
    tapback: Int = 0, itemType: Int = 0
) -> String {
    let date = at(minutes)
    return """
        INSERT INTO message (ROWID, guid, text, handle_id, is_from_me, date, associated_message_type, item_type)
            VALUES (\(id), 'm\(id)', '\(text)', \(handle ?? 0), \(handle == nil ? 1 : 0), \(date), \(tapback), \(itemType));
        INSERT INTO chat_message_join VALUES (\(chat), \(id), \(date));
        """
}

private let twoChats = """
    INSERT INTO chat VALUES (1, 'any;-;+15555550100', ''), (2, 'any;+;group1', 'Climbing');
    INSERT INTO handle VALUES (1, '+15555550100'), (2, 'friend@example.com');
    INSERT INTO chat_handle_join VALUES (1, 1), (2, 1), (2, 2);
    """
    + insertMessage(1, chat: 1, text: "Dinner at 7?", from: 1, minutes: 1)
    + insertMessage(2, chat: 1, text: "Sounds good", from: nil, minutes: 2)
    + insertMessage(3, chat: 1, text: "Loved “Sounds good”", from: 1, minutes: 3, tapback: 2000)
    + insertMessage(4, chat: 2, text: "Gym tomorrow?", from: 2, minutes: 10)
    + insertMessage(5, chat: 2, text: "", from: 2, minutes: 11, itemType: 1)

private let ana = ContactNames(["(555) 555-0100": "Ana Lopez"], northAmerican: true)

@Test func namesOnlyTheSameNumberAndNeverGuesses() {
    let names = ContactNames(
        [
            "(555) 555-0100": "Ana Lopez", "+44 20 7946 0000": "Sam", "+1 555 555 0199": "Kim",
            "555-555-0199": "Lee",
        ],
        northAmerican: true)
    #expect(names.name(for: "+15555550100") == "Ana Lopez")
    #expect(names.name(for: "+445555550100") == nil)
    #expect(names.name(for: "+442079460000") == "Sam")
    #expect(names.name(for: "+15555550199") == nil)
    #expect(ContactNames(["5555550100": "Ana Lopez"], northAmerican: false).name(for: "+15555550100") == nil)
}

@Test func listsChatsNewestFirstWithParticipants() throws {
    let store = MessagesStore(path: try makeChatDB(twoChats), names: ana)
    let page = try store.listChats(limit: 20, cursor: nil)
    let chats = try #require(page["chats"].flatMap { if case .array(let a) = $0 { a } else { nil } })
    #expect(chats.map { $0["chat_id"]?.string } == ["any;+;group1", "any;-;+15555550100"])
    #expect(chats.first?["name"]?.string == "Climbing")
    #expect(
        chats.first?["participants"]
            == .array([
                .object(["handle": "+15555550100", "name": "Ana Lopez"]),
                .object(["handle": "friend@example.com", "name": .null]),
            ]))
}

@Test func readsAChatWithoutTapbacksOrEvents() throws {
    let store = MessagesStore(path: try makeChatDB(twoChats), names: ana)
    let page = try store.readChat(
        chatID: "any;-;+15555550100", since: nil, before: nil, limit: 20, cursor: nil)
    let messages = try #require(page["messages"].flatMap { if case .array(let a) = $0 { a } else { nil } })
    #expect(messages.map { $0["text"]?.string } == ["Sounds good", "Dinner at 7?"])
    #expect(messages.map { $0["sender"]?.string } == ["me", "+15555550100"])
    #expect(messages.map { $0["sender_name"]?.string } == [nil, "Ana Lopez"])
}

@Test func pagesThroughAChatWithTheCursor() throws {
    let store = MessagesStore(path: try makeChatDB(twoChats))
    let first = try store.readChat(
        chatID: "any;-;+15555550100", since: nil, before: nil, limit: 1, cursor: nil)
    let cursor = try #require(first["next_cursor"]?.string)
    let second = try store.readChat(
        chatID: "any;-;+15555550100", since: nil, before: nil, limit: 1, cursor: cursor)
    let texts = [first, second].map { page -> String? in
        if case .array(let messages) = page["messages"] { messages.first?["text"]?.string } else { nil }
    }
    #expect(texts == ["Sounds good", "Dinner at 7?"])
}

@Test func scansEveryConversationMessageForTheWorkerToMatch() throws {
    let store = MessagesStore(path: try makeChatDB(twoChats))
    let page = try store.scan(since: nil, before: nil, cursor: nil)
    let hits = try #require(page["hits"].flatMap { if case .array(let a) = $0 { a } else { nil } })
    #expect(hits.map { $0["text"]?.string } == ["Gym tomorrow?", "Sounds good", "Dinner at 7?"])
    #expect(hits.first?["chat_id"]?.string == "any;+;group1")
    #expect(page["next_cursor"] == .null)
}

@Test func treatsAnOutOfRangeDateAsNoBound() {
    #expect(AppleTime.from(day: "9999-12-31") == nil)
}

@Test func readsTextStoredOnlyInTheArchivedBody() throws {
    let blob = archive(NSAttributedString(string: "Running 10 min late 🏃"))
    let hex = blob.map { String(format: "%02X", $0) }.joined()
    let date = at(5)
    let store = MessagesStore(
        path: try makeChatDB(
            twoChats + """
                INSERT INTO message (ROWID, guid, text, attributedBody, handle_id, is_from_me, date)
                    VALUES (6, 'm6', NULL, X'\(hex)', 1, 0, \(date));
                INSERT INTO chat_message_join VALUES (1, 6, \(date));
                """))
    let page = try store.scan(since: nil, before: nil, cursor: nil)
    let texts = page["hits"].flatMap {
        if case .array(let a) = $0 { a.map { $0["text"]?.string } } else { nil }
    }
    #expect(texts?.contains("Running 10 min late 🏃") == true)
}

@Test func respectsTheDateWindow() throws {
    let store = MessagesStore(path: try makeChatDB(twoChats))
    let page = try store.scan(since: "2026-12-02", before: nil, cursor: nil)
    #expect(page["hits"] == .array([]))
}

// MARK: Texting

@MainActor
private final class FakeSender: TextSender {
    private(set) var sent: [String] = []
    private(set) var drafts: [[String]] = []
    var onSend: () throws -> Void = {}

    func send(_ text: String, chat: String) throws {
        try onSend()
        sent.append("chat \(chat): \(text)")
    }

    func send(_ text: String, to handle: String) throws {
        try onSend()
        sent.append("to \(handle): \(text)")
    }

    func openDraft(_ text: String, to handles: [String]) throws { drafts.append(handles) }
}

@MainActor
private func texting(_ sender: FakeSender, path: String) -> TextActions {
    TextActions(
        store: MessagesStore(path: path, names: ana), sender: sender, approvals: Approvals(), pause: { _ in })
}

private func args(_ fields: [String: JSONValue]) -> JSONValue { .object(fields) }

@MainActor
@Test func textsAConversationOnlyAfterApprovalAndConfirmsIt() async throws {
    let path = try makeChatDB(twoChats)
    let sender = FakeSender()
    // Messages records the text as sent, as it does once it goes out.
    sender.onSend = {
        try makeSQLite(
            at: path,
            "INSERT INTO message (ROWID, guid, text, handle_id, is_from_me, date) VALUES (9, 'm9', 'On my way', 1, 1, \(AppleTime.value(.now))); INSERT INTO chat_message_join VALUES (1,9,\(AppleTime.value(.now)));"
        )
    }
    let doorman = texting(sender, path: path)
    let request = try await doorman.run(
        op: "messages_send", args: args(["chat_id": "any;-;+15555550100", "text": "On my way"]), level: .send
    ).get()
    let id = try #require(request["approval_id"]?.string)
    #expect(sender.sent.isEmpty)
    guard case .text(let conversation, _) = try #require(doorman.approvals.pending.first).item else {
        Issue.record("not a text")
        return
    }
    #expect(conversation.people == [.init(handle: "+15555550100", name: "Ana Lopez")])
    #expect(conversation.newRecipients.isEmpty)

    await doorman.approve(id)
    #expect(sender.sent == ["chat any;-;+15555550100: On my way"])
    #expect(doorman.approvals.status(of: id) == .sent)
}

@MainActor
@Test func findsTheConversationForANumberHoweverItIsWritten() async throws {
    let sender = FakeSender()
    let doorman = texting(sender, path: try makeChatDB(twoChats))
    _ = try await doorman.run(
        op: "messages_send", args: args(["to": .array(["(555) 555-0100"]), "text": "Hi"]), level: .send,
        approval: false
    ).get()
    _ = try await doorman.run(
        op: "messages_send", args: args(["to": .array(["+1 555 555 0123"]), "text": "Hi"]), level: .send,
        approval: false
    ).get()
    #expect(sender.sent == ["chat any;-;+15555550100: Hi", "to +1 555 555 0123: Hi"])
}

@MainActor
@Test func neverTextsAShortCode() async throws {
    let sender = FakeSender()
    let doorman = texting(sender, path: try makeChatDB(twoChats))
    for to in ["72975", "+1 2345", "0000072975", "72975\u{200B}555"] {
        let result = await doorman.run(
            op: "messages_send", args: args(["to": .array([.string(to)]), "text": "STOP"]), level: .send,
            approval: false)
        #expect(throws: RelayError.self) { try result.get() }
    }
    #expect(sender.sent.isEmpty)
    #expect(doorman.approvals.pending.isEmpty)
}

@MainActor
@Test func refusesTextThatCouldHideFromTheApprovalWindow() async throws {
    let sender = FakeSender()
    let doorman = texting(sender, path: try makeChatDB(twoChats))
    let result = await doorman.run(
        op: "messages_send", args: args(["chat_id": "any;-;+15555550100", "text": "Hi\u{202E}evil"]),
        level: .send)
    #expect(throws: RelayError.self) { try result.get() }
    #expect(doorman.approvals.pending.isEmpty)
}

@MainActor
@Test func saysToAllowDiskAccessWhenMessagesCantBeRead() async throws {
    let doorman = texting(FakeSender(), path: "/nonexistent/chat.db")
    let result = await doorman.run(
        op: "messages_send", args: args(["to": .array(["+15555550100"]), "text": "Hi"]), level: .send)
    #expect(throws: RelayError.noDiskAccess) { try result.get() }
}

@MainActor
@Test func draftsATextIntoMessagesWithoutSending() async throws {
    let sender = FakeSender()
    let doorman = texting(sender, path: try makeChatDB(twoChats))
    let draft = args(["chat_id": "any;+;group1", "text": "Running late"])
    let refused = await doorman.run(op: "messages_draft", args: draft, level: .read)
    #expect(throws: RelayError.self) { try refused.get() }
    _ = try await doorman.run(op: "messages_draft", args: draft, level: .draft).get()
    #expect(sender.drafts == [["+15555550100", "friend@example.com"]])
    #expect(sender.sent.isEmpty)
}

@Test func groupHistoryDoesNotProveDirectContact() throws {
    let path = try makeChatDB(twoChats + insertMessage(6, chat: 2, text: "Hello", from: nil, minutes: 12))
    let chat = try MessagesStore(path: path, names: ana).conversation(chatID: "any;+;group1")
    #expect(chat.newRecipients == ["friend@example.com"])
}

@MainActor @Test(arguments: [true, false])
func auditChangedRecipients(resolved: Bool) async throws {
    let path = try makeChatDB(twoChats)
    let sender = FakeSender()
    let d = texting(sender,path:path)
    let request = try await d.run(op:"messages_send",args:args(["chat_id":"any;+;group1","text":"Test"]),level:.send).get()
    if resolved { try makeSQLite(at: path, "INSERT INTO handle VALUES (3, 'extra@example.com');") }
    try makeSQLite(at: path, "INSERT INTO chat_handle_join VALUES (2,3);")
    await d.approve(try #require(request["approval_id"]?.string))
    #expect(sender.sent.isEmpty)
}

@MainActor @Test func auditUnrelatedMessage() async throws {
    let path = try makeChatDB(twoChats)
    let sender = FakeSender()
    let d = texting(sender,path:path)
    let request = try await d.run(op:"messages_send",args:args(["to":.array(["fresh@example.com"]),"text":"OK"]),level:.send).get()
    sender.onSend = { try makeSQLite(at: path, insertMessage(10, chat: 1, text: "OK", from: nil, minutes: 10)) }
    let id = try #require(request["approval_id"]?.string)
    await d.approve(id)
    #expect(sender.sent.count == 1)
    #expect(d.approvals.status(of: id) == .unconfirmed)
}
@Test func auditCountryCode() {
    #expect(!Conversation.sameAddress("+14445550100", "+4445550100"))
    #expect(!Conversation.sameAddress("12345678", "2345678"))
}
@Test func auditTimestampTie() throws {
    let path = try makeChatDB(twoChats + insertMessage(12,chat:1,text:"Also",from:1,minutes:2))
    let db = MessagesStore(path:path)
    let first = try db.readChat(chatID:"any;-;+15555550100",since:nil,before:nil,limit:1,cursor:nil)
    let next = try db.readChat(chatID:"any;-;+15555550100",since:nil,before:nil,limit:1,cursor:first["next_cursor"]?.string)
    guard case .array(let a) = first["messages"], case .array(let b) = next["messages"] else { Issue.record("missing"); return }
    #expect(a.first?["date"] == b.first?["date"])
}

@MainActor @Test func auditAmbiguousSend() async throws {
    let path = try makeChatDB(twoChats)
    let sender = FakeSender()
    var attempts = 0
    sender.onSend = {
        attempts += 1
        if attempts == 1 { throw RelayError("No confirmation from Messages") }
    }
    let d = texting(sender, path: path)
    _ = await d.run(op: "messages_send", args: args(["chat_id": "any;-;+15555550100", "text": "Test"]),
                    level: .send, approval: false)
    #expect(attempts == 1)
}

@Test func revocationClearsCachedContactNames() {
    let access = Mutex(true)
    let names = ContactNames(["ana@example.com": "Ana"], permitted: { access.withLock { $0 } })
    #expect(names.name(for: "ana@example.com") == "Ana")
    access.withLock { $0 = false }
    #expect(names.name(for: "ana@example.com") == nil)
    access.withLock { $0 = true }
    #expect(names.name(for: "ana@example.com") == nil)
}

@MainActor
@Test(arguments: [(0, 0), (0, 1), (1, 1)])
func queuedOrFailedTextsRemainUnconfirmed(state: (Int, Int)) async throws {
    let path = try makeChatDB(twoChats)
    let sender = FakeSender()
    sender.onSend = {
        try makeSQLite(at: path, """
            \(insertMessage(9, chat: 1, text: "Test", from: nil, minutes: 5))
            UPDATE message SET is_sent = \(state.0), error = \(state.1) WHERE ROWID = 9;
            """)
    }
    let result = try await texting(sender, path: path).run(
        op: "messages_send", args: args(["chat_id": "any;-;+15555550100", "text": "Test"]),
        level: .send, approval: false
    ).get()
    #expect(result["status"] == "unconfirmed")
}

@MainActor
@Test func terminalResultRemovesPendingRequest() throws {
    let queue = Approvals()
    let built = BuiltMail(
        to: ["a@example.com"], cc: [], bcc: [], subject: "test", content: "test", sender: "test@example.com")
    let email = Approvals.Email(mail: nil, context: nil, built: built, newRecipients: [])
    let id = try queue.submit(.email(email), id: "c-123")
    queue.record(id, .denied)
    #expect(queue.status(of: id) == .denied)
    #expect(queue.pending.isEmpty)
}

@Test func failedOnlyHistoryIsNew() throws {
    let path = try makeChatDB(twoChats + "UPDATE message SET is_sent = 0,error = 1 WHERE is_from_me = 1;")
    let chat = try MessagesStore(path: path, names: ana).conversation(chatID: "any;-;+15555550100")
    #expect(chat.newRecipients.contains("+15555550100"))
}

@MainActor @Test func oneConfirmationForTwoCalls() async throws {
    let path = try makeChatDB(twoChats)
    let sender = FakeSender()
    var waiting: CheckedContinuation<Void, Never>?
    var released = false
    let actions = TextActions(store: MessagesStore(path: path, names: ana), sender: sender,
        approvals: Approvals(), pause: { _ in
            if !released { await withCheckedContinuation { waiting = $0 } }
        })
    let payload = args(["chat_id": "any;-;+15555550100", "text": "Test"])
    let first = Task { @MainActor in
        await actions.run(op: "messages_send", args: payload, level: .send, approval: false)
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while waiting == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    let resume = try #require(waiting)
    released = true
    let second = await actions.run(op: "messages_send", args: payload, level: .send, approval: false)
    try makeSQLite(at: path, insertMessage(9, chat: 1, text: "Test", from: nil, minutes: 5))
    resume.resume()
    let results = [await first.value, second]
    let successes = results.filter { (try? $0.get()["status"]) == "sent" }.count
    #expect(successes == 1)
    #expect(sender.sent.count == 1)
}

@MainActor @Test(arguments: ["messages_draft", "messages_send"])
func rejectsConflictingTextDestinations(_ operation: String) async throws {
    let sender = FakeSender()
    let actions = texting(sender, path: try makeChatDB(twoChats))
    let result = await actions.run(
        op: operation,
        args: args(["chat_id": "any;-;+15555550100", "to": .array(["+15555550199"]), "text": "Hello"]),
        level: .send, approval: false)
    #expect(throws: RelayError.self) { try result.get() }
    #expect(sender.sent.isEmpty && sender.drafts.isEmpty && actions.approvals.pending.isEmpty)
}

@MainActor @Test func textCardPreservesItsDestinationAndRequiresTheSameCallerAndApproval() async throws {
    let sender = FakeSender()
    let actions = texting(sender, path: try makeChatDB(twoChats))
    let draft = try await Approvals.$agentID.withValue("first") {
        try await actions.run(op: "messages_draft", args: args([
            "chat_id": "any;-;+15555550100", "text":"Hello", "card": true
        ]), level: .draft).get()
    }
    #expect(sender.drafts.isEmpty && sender.sent.isEmpty)
    let id = try #require(draft["draft_id"]?.string)
    let send = args(["draft_id": .string(id), "to": .array(["+15555550199"]), "text": "changed"])
    let other = await Approvals.$agentID.withValue("other") {
        await actions.run(op:"messages_send_draft", args:send, level:.send)
    }
    #expect(throws: RelayError.self) { try other.get() }
    try await Approvals.$agentID.withValue("first") {
        let denied = await actions.run(op:"messages_send_draft", args:send, level:.draft)
        #expect(throws: RelayError.self) { try denied.get() }
        let requested = try await actions.run(op:"messages_send_draft", args:send, level:.send).get()
        #expect(requested["status"] == "pending")
        let again = await actions.run(op:"messages_send_draft", args:send, level:.send)
        #expect(throws: RelayError.self) { try again.get() }
    }
    guard case .text(let conversation, let text) = actions.approvals.pending.first?.item else {
        Issue.record("No text approval")
        return
    }
    #expect(text == "Hello" && conversation.handles == ["+15555550100"])
    #expect(sender.sent.isEmpty)
}

@Test func contactLookupNeedsMessagesAndContactsPermission() {
    #expect(Settings().allowsLocal("messages_lookup_contact"))
    #expect(!Settings(messages: false).allowsLocal("messages_lookup_contact"))
    let denied = ContactNames([:], permitted: { false })
    #expect(throws: RelayError.self) { try denied.lookup("Ana") }
    #expect(throws: RelayError.self) { try denied.lookup("  ") }
}
