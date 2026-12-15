import Foundation

/// Reads the Messages database read-only. Every operation is bounded in rows, scan and size.
public struct MessagesStore: Sendable {
    public static let defaultPath = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Messages/chat.db").path

    static let maxPageSize = 20
    static let scanBatch = 200
    static let maxTextLength = 4_000

    private let path: String
    let names: ContactNames

    public init(path: String = MessagesStore.defaultPath, names: ContactNames = ContactNames()) {
        self.path = path
        self.names = names
    }

    // MARK: Operations

    public func listChats(limit: Int, cursor: String?) throws -> JSONValue {
        let db = try ReadOnlyDatabase(path: path)
        var chats: [JSONValue] = []
        var lastPosition: String?
        try db.query(
            """
            SELECT c.ROWID, c.guid, c.display_name, MAX(cmj.message_date) AS last_date
            FROM chat c JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
            GROUP BY c.ROWID
            HAVING ?1 IS NULL OR (last_date, c.ROWID) < (?1, ?3)
            ORDER BY last_date DESC, c.ROWID DESC LIMIT ?2
            """,
            [Self.cursorValue(cursor), .int(Int64(Self.pageSize(limit))), Self.cursorID(cursor)]
        ) { row in
            let date = row.int(3)
            lastPosition = "\(date):\(row.int(0))"
            chats.append(
                .object([
                    "chat_id": .string(row.text(1) ?? ""),
                    "name": row.text(2).flatMap { $0.isEmpty ? nil : .string($0) } ?? .null,
                    "participants": .array(try participants(db, chat: row.int(0), requireComplete: false).map(person)),
                    "last_activity": .string(AppleTime.iso(date)),
                ]))
        }
        return Self.page("chats", chats, nextCursor: chats.count == Self.pageSize(limit) ? lastPosition : nil)
    }

    public func readChat(chatID: String, since: String?, before: String?, limit: Int, cursor: String?) throws
        -> JSONValue
    {
        let db = try ReadOnlyDatabase(path: path)
        var messages: [JSONValue] = []
        var lastPosition: String?
        try db.query(
            Self.messageSQL(
                where: "c.guid = ?1 AND cmj.message_date >= ?2 AND (cmj.message_date, m.ROWID) < (?3, ?5)", limit: true),
            [
                .text(chatID), .int(AppleTime.from(day: since) ?? 0),
                .int(Self.upperBound(before: before, cursor: cursor)), .int(Int64(Self.pageSize(limit))),
                Self.cursorID(cursor, before: before),
            ]
        ) { row in
            lastPosition = "\(row.int(Column.date)):\(row.int(8))"
            messages.append(Self.message(row).json(names: names))
        }
        return Self.page(
            "messages", messages, nextCursor: messages.count == Self.pageSize(limit) ? lastPosition : nil)
    }

    /// One fixed-size batch of messages, newest first, for the Worker to search. Matching happens
    /// only there, after redaction, so nothing the agent sees (hits, cursor) depends on hidden text.
    public func scan(since: String?, before: String?, cursor: String?) throws -> JSONValue {
        let db = try ReadOnlyDatabase(path: path)
        var rows: [JSONValue] = []
        var lastPosition: String?
        try db.query(
            Self.messageSQL(where: "cmj.message_date >= ?1 AND (cmj.message_date, m.ROWID) < (?2, ?5)", limit: true),
            [
                .int(AppleTime.from(day: since) ?? 0), .int(Self.upperBound(before: before, cursor: cursor)),
                .null, .int(Int64(Self.scanBatch)), Self.cursorID(cursor, before: before),
            ]
        ) { row in
            let date = row.int(Column.date)
            let position = "\(date):\(row.int(8))"
            lastPosition = position
            let message = Self.message(row)
            guard case .object(var object) = message.json(names: names) else { return }
            object["chat_id"] = .string(row.text(Column.chatGUID) ?? "")
            object["position"] = .string(position)
            rows.append(.object(object))
        }
        return Self.page("hits", rows, nextCursor: rows.count == Self.scanBatch ? lastPosition : nil)
    }

    // MARK: Sending

    /// An existing conversation, by the chat_id agents see.
    public func conversation(chatID: String) throws -> Conversation {
        let db = try ReadOnlyDatabase(path: path)
        var found: (rowid: Int64, name: String?)?
        try db.query("SELECT ROWID, display_name FROM chat WHERE guid = ?1", [.text(chatID)]) { row in
            found = (row.int(0), row.text(1).flatMap { $0.isEmpty ? nil : $0 })
        }
        guard let found else { throw RelayError("Unknown chat_id.") }
        return try conversation(
            db, chatID: chatID, name: found.name, handles: participants(db, chat: found.rowid))
    }

    /// The one-to-one conversation with a phone number or email address, or a new one if the
    /// owner has never texted it.
    public func conversation(with address: String) throws -> Conversation {
        let db = try ReadOnlyDatabase(path: path)
        var matches = Set<String>()
        try db.query("SELECT id FROM handle") { row in
            if let id = row.text(0), Conversation.sameAddress(id, address, northAmerican: names.northAmerican) {
                matches.insert(id)
            }
        }
        let exact = matches.filter { $0.lowercased() == address.lowercased() }
        let candidates = exact.isEmpty ? matches : exact
        guard candidates.count <= 1 else { throw RelayError("Choose a specific chat_id for this address.") }
        guard let handle = candidates.first else {
            return Conversation(
                chatID: nil, name: nil, people: [participant(address)], newRecipients: [address])
        }
        var chatID: String?
        try db.query(
            """
            SELECT c.guid FROM chat c JOIN chat_handle_join chj ON chj.chat_id = c.ROWID
            JOIN handle h ON h.ROWID = chj.handle_id
            WHERE h.id = ?1 AND (SELECT COUNT(*) FROM chat_handle_join o WHERE o.chat_id = c.ROWID) = 1
            ORDER BY c.ROWID DESC LIMIT 1
            """,
            [.text(handle)]
        ) { row in chatID = row.text(0) }
        return try conversation(db, chatID: chatID, name: nil, handles: [handle])
    }

    func lastMessageID() throws -> Int64 {
        var id: Int64 = 0
        try ReadOnlyDatabase(path: path).query("SELECT COALESCE(MAX(ROWID), 0) FROM message") {
            id = $0.int(0)
        }
        return id
    }

    @concurrent func hasSent(_ text: String, to recipient: Conversation, after id: Int64) async throws -> Bool {
        let db = try ReadOnlyDatabase(path: path)
        var sent = false
        try db.query(
            """
            SELECT m.text, m.attributedBody, c.guid, c.ROWID FROM message m
            JOIN chat_message_join j ON j.message_id = m.ROWID JOIN chat c ON c.ROWID = j.chat_id
            WHERE m.is_from_me = 1 AND m.is_sent = 1 AND m.error = 0 AND m.ROWID > ?1 AND m.item_type = 0 AND m.associated_message_type = 0
            ORDER BY m.ROWID DESC LIMIT 20
            """, [.int(id)]
        ) { row in
            if let chat = recipient.chatID {
                guard chat == row.text(2) else { return }
            } else {
                let people = try participants(db, chat: row.int(3))
                guard people.count == 1, let target = recipient.handles.first,
                    Conversation.sameAddress(people[0], target, northAmerican: names.northAmerican)
                else { return }
            }
            let body =
                row.text(0).flatMap { $0.isEmpty ? nil : $0 }
                ?? row.data(1).flatMap(Typedstream.messageText(from:))
            if body?.trimmingCharacters(in: .whitespacesAndNewlines)
                == text.trimmingCharacters(in: .whitespacesAndNewlines)
            {
                sent = true
            }
        }
        return sent
    }

    private func conversation(_ db: ReadOnlyDatabase, chatID: String?, name: String?, handles: [String])
        throws
        -> Conversation
    {
        var texted = Set<String>()
        for handle in handles {
            try db.query(
                """
                SELECT 1 FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id
                JOIN chat_message_join cmj ON cmj.chat_id = chj.chat_id
                JOIN message m ON m.ROWID = cmj.message_id
                WHERE h.id = ?1 AND m.is_from_me = 1 AND m.is_sent = 1 AND m.error = 0
                    AND (SELECT COUNT(*) FROM chat_handle_join members WHERE members.chat_id = chj.chat_id) = 1
                    AND m.item_type = 0 AND m.associated_message_type = 0 LIMIT 1
                """,
                [.text(handle)]
            ) { _ in texted.insert(handle) }
        }
        return Conversation(
            chatID: chatID, name: name, people: handles.map(participant),
            newRecipients: Set(handles).subtracting(texted))
    }

    private func participant(_ handle: String) -> Conversation.Person {
        Conversation.Person(handle: handle, name: names.name(for: handle))
    }

    // MARK: Rows

    private enum Column {
        static let guid: Int32 = 0, date: Int32 = 1, isFromMe: Int32 = 2, sender: Int32 = 3
        static let text: Int32 = 4, body: Int32 = 5, edited: Int32 = 6, chatGUID: Int32 = 7
    }

    /// Ordinary messages only: tapbacks (associated_message_type ≠ 0) and group events
    /// (item_type ≠ 0) aren't conversation text.
    private static func messageSQL(where condition: String, limit: Bool) -> String {
        """
        SELECT m.guid, cmj.message_date, m.is_from_me, h.id, m.text, m.attributedBody, m.date_edited, c.guid, m.ROWID
        FROM chat_message_join cmj
        JOIN message m ON m.ROWID = cmj.message_id
        JOIN chat c ON c.ROWID = cmj.chat_id
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE \(condition) AND m.associated_message_type = 0 AND m.item_type = 0
        ORDER BY cmj.message_date DESC, m.ROWID DESC\(limit ? " LIMIT ?4" : "")
        """
    }

    private struct Message {
        let id: String, date: Int64, sender: String, text: String, truncated: Bool, edited: Bool

        func json(names: ContactNames) -> JSONValue {
            var fields: [String: JSONValue] = [
                "id": .string(id),
                "date": .string(AppleTime.iso(date)),
                "sender": .string(sender),
                "text": .string(text),
                "text_truncated": .bool(truncated),
                "edited": .bool(edited),
            ]
            if let name = names.name(for: sender) { fields["sender_name"] = .string(name) }
            return .object(fields)
        }
    }

    /// The handle stays beside the name: the Worker recognizes short-code senders by it.
    private func person(_ handle: String) -> JSONValue {
        .object(["handle": .string(handle), "name": names.name(for: handle).map(JSONValue.string) ?? .null])
    }

    private static func message(_ row: ReadOnlyDatabase.Row) -> Message {
        let text =
            row.text(Column.text).flatMap { $0.isEmpty ? nil : $0 }
            ?? row.data(Column.body).flatMap(Typedstream.messageText(from:))
            ?? ""
        let excerpt = Excerpt.cut(text, to: maxTextLength)
        return Message(
            id: row.text(Column.guid) ?? "",
            date: row.int(Column.date),
            sender: row.int(Column.isFromMe) == 1 ? "me" : (row.text(Column.sender) ?? "unknown"),
            text: excerpt.text, truncated: excerpt.cut,
            edited: row.int(Column.edited) != 0)
    }

    private func participants(_ db: ReadOnlyDatabase, chat: Int64, requireComplete: Bool = true) throws -> [String] {
        var handles: [String] = []
        try db.query(
            "SELECT h.id FROM chat_handle_join chj LEFT JOIN handle h ON h.ROWID = chj.handle_id WHERE chj.chat_id = ?1",
            [.int(chat)]
        ) { row in
            guard let handle = row.text(0), !handle.isEmpty else {
                if requireComplete { throw RelayError("Wait for Messages to finish syncing the participants.") }
                return
            }
            handles.append(handle)
        }
        return handles
    }

    // MARK: Paging

    private static func pageSize(_ limit: Int) -> Int { min(max(limit, 1), maxPageSize) }

    private static func cursorValue(_ cursor: String?) -> ReadOnlyDatabase.Value {
        cursor?.split(separator: ":").first.flatMap { Int64($0) }.map(ReadOnlyDatabase.Value.int) ?? .null
    }

    private static func cursorID(_ cursor: String?, before: String? = nil) -> ReadOnlyDatabase.Value {
        guard let parts = cursor?.split(separator: ":"), parts.count == 2,
            let date = Int64(parts[0]), date < (AppleTime.from(day: before) ?? .max),
            let id = Int64(parts[1]) else { return .int(0) }
        return .int(id)
    }

    private static func upperBound(before: String?, cursor: String?) -> Int64 {
        let bounds = [AppleTime.from(day: before), cursor?.split(separator: ":").first.flatMap { Int64($0) }].compactMap { $0 }
        return bounds.min() ?? .max
    }

    private static func page(_ key: String, _ items: [JSONValue], nextCursor: String?) -> JSONValue {
        .object([key: .array(items), "next_cursor": nextCursor.map(JSONValue.string) ?? .null])
    }
}

/// Messages stores time since 2001-01-01 UTC: nanoseconds in current databases, seconds in old ones.
enum AppleTime {
    static let epochOffset: TimeInterval = 978_307_200

    static func date(_ value: Int64) -> Date {
        let seconds = value > 1_000_000_000_000 ? TimeInterval(value) / 1e9 : TimeInterval(value)
        return Date(timeIntervalSince1970: seconds + epochOffset)
    }

    static func value(_ date: Date) -> Int64 {
        Int64(((date.timeIntervalSince1970 - epochOffset) * 1e9).rounded())
    }

    static func iso(_ value: Int64) -> String {
        date(value).formatted(.iso8601)
    }

    /// Nanoseconds at the start of a `YYYY-MM-DD` day, UTC; nil when unparseable or out of range.
    static func from(day: String?) -> Int64? {
        guard let day, let date = try? Date(day, strategy: .iso8601.year().month().day()) else { return nil }
        return Int64(exactly: ((date.timeIntervalSince1970 - epochOffset) * 1e9).rounded())
    }
}
