import Foundation
import Testing

@testable import DoormanCore

/// A synthetic Mail store: `V10/MailData/Envelope Index` with the columns Doorman reads, plus
/// `.emlx` files named by row id.
struct FakeMail {
    let root: URL

    /// `files` maps a path under `V10` to the RFC 822 message stored there.
    init(_ inserts: String = "", files: [String: String] = [:]) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "mail-\(UUID().uuidString)")
        let data = root.appending(path: "V10/MailData")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let schema = """
            CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT, total_count INTEGER, unread_count INTEGER);
            CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
            CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
            CREATE TABLE summaries (ROWID INTEGER PRIMARY KEY, summary TEXT);
            CREATE TABLE message_global_data (ROWID INTEGER PRIMARY KEY, message_id_header TEXT);
            CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, global_message_id INTEGER, sender INTEGER,
                subject INTEGER, summary INTEGER, date_received INTEGER, mailbox INTEGER, read INTEGER,
                deleted INTEGER DEFAULT 0, conversation_id INTEGER);
            CREATE TABLE recipients (ROWID INTEGER PRIMARY KEY, message INTEGER, address INTEGER,
                type INTEGER, position INTEGER);
            INSERT INTO mailboxes VALUES (1, 'imap://ACCOUNT/INBOX', 3, 1), (2, 'imap://ACCOUNT/Sent%20Messages', 0, 0),
                (3, 'imap://ACCOUNT/Drafts', 0, 0);
            INSERT INTO addresses VALUES (1, 'ana@example.com', 'Ana Ruiz'), (2, 'me@example.com', ''),
                (3, 'bob@example.com', 'Bob');
            """
        try makeSQLite(at: data.appending(path: "Envelope Index").path, schema + inserts)
        try write(files)
    }

    /// Adds rows to the index, as Mail does while Doorman is running.
    func insert(_ sql: String) throws {
        try makeSQLite(at: root.appending(path: "V10/MailData/Envelope Index").path, sql)
    }

    func write(_ files: [String: String]) throws {
        for (path, body) in files {
            let file = root.appending(path: "V10/\(path)")
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let message = Data(body.utf8)
            let emlx =
                Data("\(message.count)\n".utf8) + message + Data("<?xml version=\"1.0\"?><plist/>".utf8)
            try emlx.write(to: file)
        }
    }

    var store: MailStore { MailStore(root: root) }
}

/// Seconds since 1970 for 2026-12-01 plus `minutes`.
func at(_ minutes: Int) -> Int { 1_796_083_200 + minutes * 60 }

func message(
    _ id: Int, subject: String, from sender: Int, minutes: Int, read: Int = 1,
    summary: String = "", mailbox: Int = 1, deleted: Int = 0, thread: Int? = nil, to recipient: Int = 2
) -> String {
    """
    INSERT INTO subjects VALUES (\(id), '\(subject)');
    INSERT INTO summaries VALUES (\(id), '\(summary)');
    INSERT INTO message_global_data VALUES (\(id), '<m\(id)@example.com>');
    INSERT INTO messages VALUES (\(id), \(id), \(sender), \(id), \(id), \(at(minutes)), \(mailbox), \(read),
        \(deleted), \(thread ?? id));
    INSERT INTO recipients VALUES (\(id * 10), \(id), \(recipient), 0, 0);
    """
}

private let inbox =
    message(1, subject: "Lunch Friday?", from: 1, minutes: 1, summary: "Want to grab lunch")
    + message(2, subject: "Invoice 1042", from: 3, minutes: 2, read: 0, summary: "Attached is the invoice")
    + message(3, subject: "Old thread", from: 1, minutes: 3, deleted: 1)
    + message(4, subject: "Sent note", from: 2, minutes: 4, mailbox: 2, thread: 1, to: 1)

private func hits(_ page: JSONValue) -> [JSONValue] {
    if case .array(let hits) = page["hits"] { hits } else { [] }
}

@Test func listsFoldersWithRoles() throws {
    let folders = try FakeMail(inbox).store.listFolders()["folders"]
    guard case .array(let list) = folders else { Issue.record("no folders"); return }
    #expect(list.map { $0["name"]?.string } == ["INBOX", "Sent Messages", "Drafts"])
    #expect(list.map { $0["role"]?.string } == ["inbox", "sent", "drafts"])
}

@Test func scansNewestFirstSkippingDeleted() throws {
    let page = try FakeMail(inbox).store.scan(
        folder: nil, from: nil, to: nil, since: nil, before: nil, unread: nil, cursor: nil)
    #expect(hits(page).map { $0["subject"]?.string } == ["Sent note", "Invoice 1042", "Lunch Friday?"])
    #expect(hits(page).last?["from"]?.string == "Ana Ruiz <ana@example.com>")
    #expect(hits(page).last?["snippet"]?.string == "Want to grab lunch")
}

@Test(arguments: [
    (["folder": "2"], ["Sent note"]),
    (["from": "bob@"], ["Invoice 1042"]),
    (["from": "ana ruiz"], ["Lunch Friday?"]),
    (["to": "me@example"], ["Invoice 1042", "Lunch Friday?"]),
    (["unread": "true"], ["Invoice 1042"]),
    (["since": "2026-12-02"], []),
    (["from": "%"], []),
])
func filtersByStructuredFields(filter: [String: String], expected: [String]) throws {
    let page = try FakeMail(inbox).store.scan(
        folder: filter["folder"], from: filter["from"], to: filter["to"], since: filter["since"],
        before: nil, unread: filter["unread"] == "true", cursor: nil)
    #expect(hits(page).compactMap { $0["subject"]?.string } == expected)
}

@Test func pagesWithoutSkippingMessagesFromTheSameSecond() throws {
    let many = (1...(MailStore.scanBatch + 5)).map { message($0, subject: "s\($0)", from: 1, minutes: 0) }
        .joined()
    let store = try FakeMail(many).store
    let first = try store.scan(
        folder: nil, from: nil, to: nil, since: nil, before: nil, unread: nil, cursor: nil)
    let cursor = try #require(first["next_cursor"]?.string)
    let second = try store.scan(
        folder: nil, from: nil, to: nil, since: nil, before: nil, unread: nil, cursor: cursor)
    let ids = Set((hits(first) + hits(second)).compactMap { $0["id"]?.string })
    #expect(ids.count == MailStore.scanBatch + 5)
    #expect(second["next_cursor"] == .null)
}

let storeID = "6F1D2C3B-0000-4000-8000-000000000001"
private let lunch = "Subject: Lunch Friday?\r\nFrom: ana@example.com\r\n\r\nNoon at the usual place?\r\n"

@Test func readsHeadersRecipientsAndBody() throws {
    let mail = try FakeMail(inbox, files: ["ACCOUNT/INBOX.mbox/\(storeID)/Data/Messages/1.emlx": lunch])
    let read = try mail.store.read(id: "1")
    #expect(read["subject"]?.string == "Lunch Friday?")
    #expect(read["to"]?.strings == ["me@example.com"])
    #expect(read["message_id"]?.string == "<m1@example.com>")
    #expect(read["body"]?.string?.contains("Noon at the usual place?") == true)
}

@Test func findsMessageFilesWhereMailPutsThem() throws {
    let rows = message(7, subject: "Lunch Friday?", from: 1, minutes: 0)
        + message(142857, subject: "Lunch Friday?", from: 1, minutes: 0)
    let mail = try FakeMail(rows, files: [
        "ACCOUNT/Work/Clients.mbox/\(storeID)/Data/2/4/1/Messages/142857.partial.emlx":
            "Message-ID: <m142857@example.com>\r\n" + lunch,
        "Mailboxes/Elsewhere.mbox/Messages/7.emlx": "Message-ID: <m7@example.com>\r\n" + lunch,
    ])
    let store = mail.store
    #expect(
        store.file(for: 142857, mailbox: "imap://ACCOUNT/Work/Clients")?.lastPathComponent
            == "142857.partial.emlx")
    #expect(MailStore.candidates(rowid: 5, mailbox: "imap://ACCOUNT/../../etc", store: store.store).isEmpty)
    #expect(store.file(for: 7, mailbox: "local://Other/INBOX")?.lastPathComponent == "7.emlx")
}

@Test func saysWhenTheBodyIsNotDownloaded() throws {
    let read = try FakeMail(inbox).store.read(id: "2")
    #expect(read["body"]?.string == "")
    #expect(read["body_status"] != nil)
}

@Test func refusesDeletedAndUnknownMessages() throws {
    let store = try FakeMail(inbox).store
    #expect(throws: RelayError.self) { try store.read(id: "3") }
    #expect(throws: RelayError.self) { try store.read(id: "999") }
}

private let invoiceFile = "ACCOUNT/INBOX.mbox/\(storeID)/Data/Messages/2.emlx"

@Test func searchesBodiesOnlyWhenAskedTo() throws {
    let store = try FakeMail(
        inbox, files: [invoiceFile: "Subject: Invoice 1042\r\n\r\nPayable to Acme by wire.\r\n"]
    ).store
    func invoiceMatchText(_ includeBodies: Bool) throws -> String? {
        let page = try store.scan(
            folder: "1", from: "bob@", to: nil, since: nil, before: nil, unread: nil,
            includeBodies: includeBodies,
            cursor: nil)
        return hits(page).first?["match_body"]?.string
    }
    #expect(try invoiceMatchText(true)?.contains("Payable to Acme") == true)
    #expect(try invoiceMatchText(false) == nil)
}

@Test func readsAThreadOldestFirst() throws {
    let thread = try FakeMail(inbox).store.readThread(id: "1")
    guard case .array(let messages) = thread["messages"] else { Issue.record("no messages"); return }
    #expect(messages.map { $0["subject"]?.string } == ["Lunch Friday?", "Sent note"])
}

@Test func locatesAMessageForMailScripting() throws {
    let store = try FakeMail(inbox).store
    #expect(
        try store.locator(id: "4") == MailStore.Locator(account: "ACCOUNT", mailbox: "Sent Messages", id: 4))
    #expect(throws: RelayError.self) { try store.locator(id: "3") }
}

@Test func knowsWhoTheOwnerHasEmailed() throws {
    let store = try FakeMail(inbox).store
    #expect(try store.hasSentTo("ANA@example.com"))
    #expect(try !store.hasSentTo("bob@example.com"))
}

@Test func findsTheNewestMessageInAFolderByRoleAndSubject() throws {
    let store = try FakeMail(inbox).store
    let start = Date(timeIntervalSince1970: TimeInterval(at(0)))
    #expect(try store.newest(role: "sent", subject: "Sent note", after: start) == 4)
    #expect(try store.newest(role: "sent", subject: "Lunch Friday?", after: start) == nil)
    #expect(
        try store.newest(role: "sent", subject: "Sent note", after: start.addingTimeInterval(3600)) == nil)
}

@Test func givesRolesOnlyToTopLevelFolders() {
    #expect(MailStore.role(of: "Drafts") == "drafts")
    #expect(MailStore.role(of: "Clients/Drafts") == nil)
}

private let withAttachments = """
    Subject: Menu\r
    Content-Type: multipart/mixed; boundary="b"\r
    \r
    --b\r
    Content-Type: text/plain\r
    \r
    See attached.\r
    --b\r
    Content-Type: application/pdf; name="menu.pdf"\r
    Content-Disposition: attachment; filename="menu.pdf"\r
    Content-Transfer-Encoding: base64\r
    \r
    JVBERi0xLjcK\r
    --b\r
    Content-Type: text/plain; name="notes.txt"\r
    Content-Disposition: attachment; filename="notes.txt"\r
    \r
    Bring cash.\r
    --b--\r

    """

@Test func returnsFilesAsBytesAndTextFilesAsText() throws {
    let store = try FakeMail(
        inbox, files: ["ACCOUNT/INBOX.mbox/\(storeID)/Data/Messages/1.emlx": withAttachments]
    ).store
    let pdf = try store.attachment(id: "1", index: 0)
    #expect(pdf["mime_type"] == "application/pdf")
    #expect(pdf["data_base64"]?.string.flatMap { Data(base64Encoded: $0) } == Data("%PDF-1.7\n".utf8))
    #expect(try store.attachment(id: "1", index: 1)["text"]?.string?.hasPrefix("Bring cash.") == true)
    #expect(throws: RelayError.self) { try store.attachment(id: "1", index: 2) }
}

@Test func findsAPartlyDownloadedEmailsAttachmentWhereMailSavedIt() throws {
    let partial = withAttachments.replacingOccurrences(of: "JVBERi0xLjcK\r\n", with: "")
    let folder = "ACCOUNT/INBOX.mbox/\(storeID)/Data"
    let mail = try FakeMail(inbox, files: ["\(folder)/Messages/1.partial.emlx": partial])
    let saved = mail.root.appending(path: "V10/\(folder)/Attachments/1/2/menu.pdf")
    try FileManager.default.createDirectory(
        at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("%PDF-1.7 saved".utf8).write(to: saved)
    let pdf = try mail.store.attachment(id: "1", index: 0)
    #expect(pdf["data_base64"]?.string.flatMap { Data(base64Encoded: $0) } == Data("%PDF-1.7 saved".utf8))
    #expect(pdf["mime_type"] == "application/pdf")
}

@Test func refusesAttachmentsOfAnEmailWithAnotherEmailInside() throws {
    let nested = """
        Subject: Fwd\r
        Content-Type: multipart/mixed; boundary="b"\r
        \r
        --b\r
        Content-Type: text/plain\r
        \r
        See below.\r
        --b\r
        Content-Type: message/rfc822\r
        \r
        Subject: Reset\r
        Content-Type: multipart/mixed; boundary="c"\r
        \r
        --c\r
        Content-Type: text/plain; name="link.txt"\r
        Content-Disposition: attachment; filename="link.txt"\r
        \r
        https://example.com/reset\r
        --c--\r
        --b--\r

        """
    let store = try FakeMail(inbox, files: ["ACCOUNT/INBOX.mbox/\(storeID)/Data/Messages/1.emlx": nested])
        .store
    #expect(try store.read(id: "1")["contains_email"] == .bool(true))
    #expect(throws: RelayError.self) { try store.attachment(id: "1", index: 0) }
}

@Test func readsEveryTextPartForTheForwardCheck() throws {
    let twoParts = """
        Subject: Welcome\r
        Content-Type: multipart/mixed; boundary="b"\r
        \r
        --b\r
        Content-Type: text/plain\r
        \r
        View this email in a browser.\r
        --b\r
        Content-Type: text/html\r
        \r
        <p><a href="https://example.com/reset/aB3dE5gH7jK9mN1pQ3sT">Reset your password</a></p>\r
        --b--\r

        """
    let store = try FakeMail(inbox, files: ["ACCOUNT/INBOX.mbox/\(storeID)/Data/Messages/1.emlx": twoParts])
        .store
    #expect(try store.read(id: "1")["body"]?.string?.contains("example.com/reset") == false)
    #expect(try store.read(id: "1", allParts: true)["body"]?.string?.contains("example.com/reset") == true)
}

@Test func reportsAnEmailItCouldNotReadEveryPartOf() throws {
    let broken = """
        Subject: Hi\r
        Content-Type: multipart/mixed; boundary="b"\r
        \r
        --b\r
        Content-Type: text/plain\r
        \r
        Hello.\r
        --b\r
        Content-Type: multipart/alternative\r
        \r
        Unreadable without a boundary.\r
        --b--\r

        """
    let store = try FakeMail(inbox, files: ["ACCOUNT/INBOX.mbox/\(storeID)/Data/Messages/1.emlx": broken])
        .store
    #expect(try store.read(id: "1", allParts: true)["all_parts"] == .bool(false))
}

@Test func distinctPartialAttachments() throws {
    let partial = withAttachments.replacingOccurrences(of: "JVBERi0xLjcK\r\n", with: "")
        .replacingOccurrences(of: "notes.txt", with: "menu.pdf")
        .replacingOccurrences(of: "Bring cash.\r\n", with: "")
        .replacingOccurrences(of: "text/plain; name=", with: "application/pdf; name=")
    let folder = "ACCOUNT/INBOX.mbox/\(storeID)/Data"
    let mail = try FakeMail(inbox, files: ["\(folder)/Messages/1.partial.emlx": partial])
    for n in [2,3] {
        let file = mail.root.appending(path: "V10/\(folder)/Attachments/1/\(n)/menu.pdf")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("PDF-\(n)".utf8).write(to: file)
    }
    for index in [0,1] {
        if let result = try? mail.store.attachment(id: "1", index: index) {
            #expect(result["data_base64"]?.string == Data("PDF-\(index+2)".utf8).base64EncodedString())
        }
    }
}

@Test(arguments: ["", "iCloud/Inbox", "9223372036854775808"])
func malformedFolderNeverSearchesAllMailboxes(folder: String) throws {
    let store = try FakeMail(inbox).store
    #expect(throws: RelayError.self) {
        try store.scan(folder: folder, from: nil, to: nil, since: nil, before: nil, unread: nil, cursor: nil)
    }
}

@Test(arguments: [true, false])
func completeUnicodeBodyIsNeverFlaggedAsCut(allParts: Bool) throws {
    let text = "Hello 👋 e\u{301}"
    let store = try FakeMail(inbox, files: [invoiceFile: "Content-Type: text/plain; charset=utf-8\r\n\r\n" + text]).store
    let result = try store.read(id: "2", allParts: allParts)
    #expect(result["body"]?.string == text)
    #expect(result["body_truncated"] == false)
}

@Test(arguments: [20_001, MailStore.maxAllPartsLength, MailStore.maxAllPartsLength + 1])
func allPartsHasAnIndependentLimit(length: Int) throws {
    let text = String(repeating: "x", count: length)
    let store = try FakeMail(inbox, files: [invoiceFile: "Subject: Invoice\r\n\r\n" + text]).store
    #expect(try store.read(id: "2")["body_truncated"] == true)
    let result = try store.read(id: "2", allParts: true)
    #expect(result["body"]?.string?.count == min(length, MailStore.maxAllPartsLength))
    #expect(result["body_truncated"] == .bool(length > MailStore.maxAllPartsLength))
}

@Test func ignoresBackupsAndRejectsAmbiguousMailFiles() throws {
    let other = "6F1D2C3B-0000-4000-8000-000000000002"
    let rows = (7...10).map { message($0, subject: "Lunch", from: 1, minutes: 0) }.joined()
    let store = try FakeMail(rows, files: [
        "Elsewhere/7-backup.emlx": "Message-ID: <m7@example.com>\r\n" + lunch,
        "Elsewhere/8.emlx": "Message-ID: <m8@example.com>\r\n" + lunch,
        "Another/8.emlx": "Message-ID: <m8@example.com>\r\n" + lunch,
        "Third/8.partial.emlx": "Message-ID: <m8@example.com>\r\n" + lunch,
        "ACCOUNT/INBOX.mbox/\(storeID)/Data/Messages/9.emlx": lunch,
        "ACCOUNT/INBOX.mbox/\(other)/Data/Messages/9.emlx": lunch,
        "Elsewhere/10.partial.emlx": "Message-ID: <m10@example.com>\r\n" + lunch,
    ]).store
    for id: Int64 in [7, 8, 9] {
        #expect(store.file(for: id, mailbox: "imap://ACCOUNT/INBOX") == nil)
    }
    #expect(store.file(for: 10, mailbox: "imap://ACCOUNT/INBOX")?.lastPathComponent == "10.partial.emlx")
}

@Test func rechecksFallbackIdentityEvenWhenThePathIsCached() throws {
    let path = "Other/Messages/1.emlx"
    let mail = try FakeMail(inbox, files: [path: "Message-ID: <m1@example.com>\r\n" + lunch])
    let store = mail.store
    #expect(try store.read(id: "1")["body"]?.string?.contains("Noon") == true)
    try mail.write([path: "Message-ID: <other@example.com>\r\n" + lunch])
    #expect(try store.read(id: "1")["body_status"] != nil)
}

@Test func toSearchExcludesCopies() throws {
    let store = try FakeMail(inbox + "\nINSERT INTO recipients VALUES (999, 1, 3, 1, 0);").store
    let page = try store.scan(folder: nil, from: nil, to: "bob@", since: nil, before: nil, unread: nil, cursor: nil)
    #expect(hits(page).isEmpty)
}
