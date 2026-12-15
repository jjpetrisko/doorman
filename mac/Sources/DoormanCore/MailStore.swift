import CryptoKit
import Foundation
import Synchronization
import UniformTypeIdentifiers

/// Reads Apple Mail's local store read-only: `Envelope Index` for search and listing, and the
/// message's `.emlx` file for its body. Free-text matching is left to the Worker (see `scan`).
public final class MailStore: Sendable {
    public static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appending(
        path: "Library/Mail")

    static let scanBatch = 200
    static let bodyMatchLength = 4000
    /// Raw HTML is large, and the forward check must see all of it.
    static let maxAllPartsLength = 400_000
    static let threadLimit = 25
    /// Mail cuts its previews to about this length, so a preview this long may end mid-sentence.
    static let previewCutLength = 150
    private let root: URL
    private let files = Mutex<FileIndex>(FileIndex())

    private struct FileIndex {
        var store: URL?
        var paths: [Int64: URL] = [:]
        var builtAt: Date = .distantPast
    }

    public init(root: URL = MailStore.defaultRoot) {
        self.root = root
    }

    // MARK: Operations

    public func listFolders() throws -> JSONValue {
        var folders: [JSONValue] = []
        try database().query("SELECT ROWID, url, total_count, unread_count FROM mailboxes ORDER BY ROWID") {
            row in
            let name = Self.folderName(url: row.text(1) ?? "")
            guard !name.isEmpty else { return }
            folders.append(
                .object([
                    "id": .string(String(row.int(0))),
                    "name": .string(name),
                    "role": Self.role(of: name).map(JSONValue.string) ?? .null,
                    "total": .number(Double(row.int(2))),
                    "unread": .number(Double(row.int(3))),
                ]))
        }
        return .object(["folders": .array(folders)])
    }

    /// A fixed batch of candidates, newest first, filtered only by structured fields (folder,
    /// people, dates, unread). The Worker matches free-text queries against the redacted fields;
    /// with `includeBodies` each hit also carries the start of its body as `match_body`.
    public func scan(
        folder: String?, from: String?, to: String?, since: String?, before: String?,
        unread: Bool?, includeBodies: Bool = false, includeRecipients: Bool = false, cursor: String?
    ) throws -> JSONValue {
        let folderID = try folder.map { value in
            guard let id = Int64(value) else { throw RelayError("Unknown folder id.") }
            return id
        }
        let position = Cursor(cursor)
        var hits: [JSONValue] = []
        var last: Cursor?
        let db = try database()
        try db.query(
            """
            SELECT m.ROWID, m.date_received, m.read, s.subject, a.address, a.comment, sm.summary, mb.url,
                m.conversation_id
            FROM messages m
            JOIN mailboxes mb ON mb.ROWID = m.mailbox
            LEFT JOIN subjects s ON s.ROWID = m.subject
            LEFT JOIN addresses a ON a.ROWID = m.sender
            LEFT JOIN summaries sm ON sm.ROWID = m.summary
            WHERE m.deleted = 0
              AND (?1 IS NULL OR m.mailbox = ?1)
              AND (?2 IS NULL OR a.address LIKE ?2 ESCAPE '\\' OR a.comment LIKE ?2 ESCAPE '\\')
              AND (?3 IS NULL OR EXISTS (SELECT 1 FROM recipients r JOIN addresses ra ON ra.ROWID = r.address
                   WHERE r.message = m.ROWID AND r.type = 0 AND (ra.address LIKE ?3 ESCAPE '\\' OR ra.comment LIKE ?3 ESCAPE '\\')))
              AND m.date_received >= ?4 AND m.date_received < ?5
              AND (?6 IS NULL OR m.read = 0)
              AND (m.date_received < ?7 OR (m.date_received = ?7 AND m.ROWID < ?8))
            ORDER BY m.date_received DESC, m.ROWID DESC
            LIMIT ?9
            """,
            [
                folderID.map(ReadOnlyDatabase.Value.int) ?? .null,
                Self.likePattern(from), Self.likePattern(to),
                .int(Self.unixSeconds(day: since) ?? 0), .int(Self.unixSeconds(day: before) ?? .max),
                unread == true ? .int(1) : .null,
                .int(position.date), .int(position.rowid), .int(Int64(Self.scanBatch)),
            ]
        ) { row in
            last = Cursor(date: row.int(1), rowid: row.int(0))
            let subject = row.text(3) ?? ""
            let sender = Self.person(address: row.text(4), name: row.text(5))
            let preview = row.text(6) ?? ""
            let snippet = Excerpt.cut(preview, to: 300, wasCut: preview.count >= Self.previewCutLength)
            var matchBody: (text: String, cut: Bool)?
            if includeBodies, let body = body(for: row.int(0), mailbox: row.text(7) ?? "") {
                matchBody = Excerpt.cut(body.text, to: Self.bodyMatchLength, wasCut: body.textWasTruncated)
            }
            hits.append(
                .object([
                    "id": .string(String(row.int(0))),
                    "folder": .string(Self.folderName(url: row.text(7) ?? "")),
                    "from": .string(sender),
                    "match_to": includeRecipients
                        ? .array(try recipients(db, message: row.int(0), type: 0).map(JSONValue.string)) : .null,
                    "subject": .string(subject),
                    "date": .string(
                        Date(timeIntervalSince1970: TimeInterval(row.int(1))).formatted(.iso8601)),
                    "unread": .bool(row.int(2) == 0),
                    "thread_id": .string(String(row.int(8))),
                    "snippet": .string(snippet.text),
                    "snippet_truncated": .bool(snippet.cut),
                    "match_body": matchBody.map { .string($0.text) } ?? .null,
                    "match_body_truncated": .bool(matchBody?.cut ?? false),
                    "position": .string(Cursor(date: row.int(1), rowid: row.int(0)).description),
                ]))
        }
        let next = hits.count == Self.scanBatch ? last.map { JSONValue.string($0.description) } : nil
        return .object(["hits": .array(hits), "next_cursor": next ?? .null])
    }

    /// One message. With `allParts`, the body joins every text part rather than the best one.
    public func read(id: String, allParts: Bool = false) throws -> JSONValue {
        guard let rowid = Int64(id) else { throw RelayError("Unknown message id.") }
        var header: [String: JSONValue]?
        var mailboxURL = ""
        let db = try database()
        try db.query(
            """
            SELECT s.subject, a.address, a.comment, m.date_received, mb.url, g.message_id_header, m.conversation_id
            FROM messages m
            JOIN mailboxes mb ON mb.ROWID = m.mailbox
            LEFT JOIN subjects s ON s.ROWID = m.subject
            LEFT JOIN addresses a ON a.ROWID = m.sender
            LEFT JOIN message_global_data g ON g.ROWID = m.global_message_id
            WHERE m.ROWID = ?1 AND m.deleted = 0
            """,
            [.int(rowid)]
        ) { row in
            mailboxURL = row.text(4) ?? ""
            header = [
                "id": .string(id),
                "subject": .string(row.text(0) ?? ""),
                "from": .string(Self.person(address: row.text(1), name: row.text(2))),
                "date": .string(Date(timeIntervalSince1970: TimeInterval(row.int(3))).formatted(.iso8601)),
                "folder": .string(Self.folderName(url: row.text(4) ?? "")),
                "message_id": row.text(5).map(JSONValue.string) ?? .null,
                "thread_id": .string(String(row.int(6))),
            ]
        }
        guard var message = header else { throw RelayError("Unknown message id.") }
        message["to"] = .array(try recipients(db, message: rowid, type: 0).map(JSONValue.string))
        message["cc"] = .array(try recipients(db, message: rowid, type: 1).map(JSONValue.string))
        guard let email = body(for: rowid, mailbox: mailboxURL) else {
            message["body"] = .string("")
            message["body_status"] = .string("This email isn’t downloaded on this Mac yet.")
            return .object(message)
        }
        if allParts {
            let text = email.allText.prefix(Self.maxAllPartsLength)
            message["body"] = .string(String(text))
            message["body_truncated"] = .bool(email.allTextWasTruncated || text.endIndex != email.allText.endIndex)
        } else {
            message["body"] = .string(email.text)
            message["body_truncated"] = .bool(email.textWasTruncated)
        }
        message["contains_email"] = .bool(email.containsEmail)
        message["all_parts"] = .bool(allParts && email.readEveryPart)
        message["attachments"] = .array(email.attachmentNames.map(JSONValue.string))
        return .object(message)
    }

    /// The newest messages of a conversation, oldest first, each as `read` returns it.
    public func readThread(id: String) throws -> JSONValue {
        guard let conversation = Int64(id) else { throw RelayError("Unknown thread id.") }
        var ids: [Int64] = []
        try database().query(
            """
            SELECT ROWID FROM messages WHERE conversation_id = ?1 AND deleted = 0
            ORDER BY date_received DESC, ROWID DESC LIMIT ?2
            """,
            [.int(conversation), .int(Int64(Self.threadLimit))]
        ) { row in ids.append(row.int(0)) }
        guard !ids.isEmpty else { throw RelayError("Unknown thread id.") }
        return .object(["messages": .array(try ids.reversed().map { try read(id: String($0)) })])
    }

    /// The attachments a forward or reply of this email could carry; nil unless the whole email
    /// was read and every part it carries has a name a list can show (an attached email, an
    /// inline image or a part past the walk's limits can't be).
    public func attachmentsToCarry(id: String) throws -> [String]? {
        guard let rowid = Int64(id) else { throw RelayError("Unknown message id.") }
        var mailboxURL: String?
        try database().query(
            "SELECT mb.url FROM messages m JOIN mailboxes mb ON mb.ROWID = m.mailbox WHERE m.ROWID = ?1 AND m.deleted = 0",
            [.int(rowid)]
        ) { row in mailboxURL = row.text(0) }
        guard let mailboxURL, let email = body(for: rowid, mailbox: mailboxURL), email.readEveryPart,
            !email.containsEmail, !email.hasUnnamedParts
        else { return nil }
        return email.attachmentNames
    }

    /// Where Mail's scripting interface finds a message: its account, mailbox path and id.
    public struct Locator: Equatable, Sendable {
        public let account: String
        public let mailbox: String
        public let id: Int64
    }

    public func locator(id: String) throws -> Locator {
        guard let rowid = Int64(id) else { throw RelayError("Unknown message id.") }
        var url: URL?
        try database().query(
            "SELECT mb.url FROM messages m JOIN mailboxes mb ON mb.ROWID = m.mailbox WHERE m.ROWID = ?1 AND m.deleted = 0",
            [.int(rowid)]
        ) { row in url = row.text(0).flatMap(URL.init(string:)) }
        guard let url, let account = url.host(), !Self.folderName(url: url.absoluteString).isEmpty else {
            throw RelayError("Unknown message id.")
        }
        return Locator(account: account, mailbox: Self.folderName(url: url.absoluteString), id: rowid)
    }

    /// Whether any message in a Sent folder went to `address`.
    public func hasSentTo(_ address: String) throws -> Bool {
        let sent = try mailboxes(role: "sent")
        guard !sent.isEmpty else { return false }
        var found = false
        try database().query(
            """
            SELECT 1 FROM recipients r JOIN addresses a ON a.ROWID = r.address JOIN messages m ON m.ROWID = r.message
            WHERE a.address = ?1 COLLATE NOCASE AND m.mailbox IN (\(sent.map(String.init).joined(separator: ",")))
            LIMIT 1
            """,
            [.text(address)]
        ) { _ in found = true }
        return found
    }

    /// A message's subject and its sender's bare address, never their display name.
    public func header(id: String) throws -> (subject: String, sender: String) {
        guard let rowid = Int64(id) else { throw RelayError("Unknown message id.") }
        var header: (String, String)?
        try database().query(
            """
            SELECT s.subject, a.address FROM messages m
            LEFT JOIN subjects s ON s.ROWID = m.subject LEFT JOIN addresses a ON a.ROWID = m.sender
            WHERE m.ROWID = ?1 AND m.deleted = 0
            """,
            [.int(rowid)]
        ) { row in header = (row.text(0) ?? "", row.text(1) ?? "") }
        guard let header else { throw RelayError("Unknown message id.") }
        return header
    }

    /// The highest message id in any Drafts folder, so newly saved drafts can be told apart.
    public func newestDraftID() throws -> Int64 {
        let drafts = try mailboxes(role: "drafts")
        var id: Int64 = 0
        try database().query(
            "SELECT COALESCE(MAX(ROWID), 0) FROM messages WHERE mailbox IN (\(drafts.map(String.init).joined(separator: ",")))"
        ) { row in id = row.int(0) }
        return id
    }

    struct Draft: Equatable, Codable {
        let id: String
        let digest: Data
        var replyID: String?
        var sourceDigest: Data?
    }

    func originalDigest(_ id: String) throws -> Data {
        guard let row = Int64(id) else { throw RelayError("Invalid original message.") }
        let mailbox = try locatorURL(row)
        guard let url = file(for: row, mailbox: mailbox),
            let data = try? Data(contentsOf: url), let email = EmailMessage.parse(emlx: data),
            email.readEveryPart, !email.containsEmail, !email.hasUnnamedParts
        else { throw RelayError("Download the original message in Mail first.") }
        var hash = SHA256()
        hash.update(data: Data(mailbox.utf8))
        hash.update(data: data)
        for index in email.attachmentNames.indices {
            guard let attachment = EmailMessage.attachment(emlx: data, index: index) else {
                throw RelayError("Use Mail to forward attachments that can’t be verified.")
            }
            hash.update(data: attachment.data)
        }
        return Data(hash.finalize())
    }

    func matches(_ draft: Draft) throws -> Bool {
        try self.draft(id: draft.id)?.digest == draft.digest
    }

    @concurrent func drafts(after id: Int64, matching mail: OutgoingMail) async throws -> [Draft] {
        let drafts = try mailboxes(role: "drafts")
        var candidates: [Int64] = []
        try database().query(
            """
            SELECT ROWID FROM messages WHERE ROWID > ?1 AND deleted = 0
              AND mailbox IN (\(drafts.map(String.init).joined(separator: ",")))
            """,
            [.int(id)]
        ) { row in candidates.append(row.int(0)) }
        let fields = mail.draftFields
        return try candidates.compactMap { try draft(id: String($0), matching: fields) }
    }

    /// The newest message in a folder with `role` and exactly this subject received since `after`.
    public func newest(role: String, subject: String, after: Date) throws -> Int64? {
        try recent(role: role, subject: subject, after: after, baseline: 0).first
    }

    private func recent(role: String, subject: String, after: Date, baseline: Int64) throws -> [Int64] {
        let boxes = try mailboxes(role: role)
        guard !boxes.isEmpty else { return [] }
        var ids: [Int64] = []
        try database().query(
            """
            SELECT m.ROWID FROM messages m JOIN subjects s ON s.ROWID = m.subject
            WHERE m.deleted = 0 AND s.subject = ?1 AND m.date_received >= ?2 AND m.ROWID > ?3
              AND m.mailbox IN (\(boxes.map(String.init).joined(separator: ",")))
            ORDER BY m.date_received DESC, m.ROWID DESC LIMIT 32
            """,
            [.text(subject), .int(Int64(after.timeIntervalSince1970.rounded(.down))), .int(baseline)]
        ) { row in ids.append(row.int(0)) }
        return ids
    }

    // Mail may move an existing Outbox row into Sent and keep its composition timestamp.
    func sentRows(subject: String, since start: Date) throws -> Set<Int64> {
        let boxes = try mailboxes(role: "sent")
        guard !boxes.isEmpty else { return [] }
        var ids = Set<Int64>()
        try database().query(
            """
            SELECT m.ROWID FROM messages m JOIN subjects s ON s.ROWID = m.subject
            WHERE m.deleted = 0 AND s.subject = ?1 AND m.date_received >= ?2
              AND m.mailbox IN (\(boxes.map(String.init).joined(separator: ",")))
            """,
            [.text(subject), .int(Int64(start.timeIntervalSince1970.rounded(.down)))]
        ) { ids.insert($0.int(0)) }
        return ids
    }

    @concurrent func confirms(_ built: BuiltMail, since start: Date, excluding baseline: Set<Int64>) async throws -> Bool {
        let candidates = try sentRows(subject: built.subject, since: start).subtracting(baseline)
        return candidates.contains { (try? matchesSent($0, built)) == true }
    }

    private func matchesSent(_ id: Int64, _ built: BuiltMail) throws -> Bool {
        let db = try database()
        for (type, expected) in [built.to, built.cc, built.bcc].enumerated() {
            let actual = try recipientAddresses(db, message: id, type: Int64(type))
            guard BuiltMail.addresses(actual) == BuiltMail.addresses(expected) else { return false }
        }
        let info = try header(id: String(id))
        if !built.sender.isEmpty {
            let address = built.sender.split(separator: "<").last.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "> ")) }
            guard address?.lowercased() == info.sender.lowercased() else { return false }
        }
        guard let file = file(for: id, mailbox: try locatorURL(id)),
            let email = EmailMessage.parse(emlx: try Data(contentsOf: file), maxTextLength: 100_100),
            !email.textWasTruncated,
            OutgoingMail.normalized(email.text) == OutgoingMail.normalized(built.content),
            email.attachmentNames == built.attachments else { return false }
        return true
    }

    func draft(id: String, matching expected: OutgoingMail.DraftFields? = nil) throws -> Draft? {
        guard let rowid = Int64(id) else { return nil }
        let drafts = try mailboxes(role: "drafts")
        var subject: String?
        var mailbox = ""
        try database().query(
            """
            SELECT s.subject, mb.url FROM messages m JOIN subjects s ON s.ROWID = m.subject
            JOIN mailboxes mb ON mb.ROWID = m.mailbox
            WHERE m.ROWID = ?1 AND m.deleted = 0 AND m.mailbox IN (\(drafts.map(String.init).joined(separator: ",")))
            """,
            [.int(rowid)]
        ) { row in
            subject = row.text(0)
            mailbox = row.text(1) ?? ""
        }
        guard let subject, let file = file(for: rowid, mailbox: mailbox),
            let data = try? Data(contentsOf: file),
            let email = EmailMessage.parse(emlx: data, maxTextLength: 100_100),
            email.readEveryPart, !email.textWasTruncated, !email.hasUnnamedParts, !email.containsEmail,
            email.attachmentNames.isEmpty, email.headers["bcc", default: ""].isEmpty
        else { return nil }
        let db = try database()
        guard try recipientAddresses(db, message: rowid, type: 2).isEmpty else { return nil }
        let fields = OutgoingMail.DraftFields(
            subject: subject, to: BuiltMail.addresses(try recipientAddresses(db, message: rowid, type: 0)),
            cc: BuiltMail.addresses(try recipientAddresses(db, message: rowid, type: 1)),
            body: OutgoingMail.normalized(email.text))
        guard expected == nil || fields == expected else { return nil }

        // Bind authority to the account and the entire saved file, including edits absent from the index.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hash = SHA256()
        hash.update(data: try encoder.encode(["draft-v2", id, mailbox]))
        hash.update(data: try encoder.encode(fields))
        hash.update(data: data)
        return Draft(id: id, digest: Data(hash.finalize()))
    }

    private func mailboxes(role: String) throws -> [Int64] {
        var ids: [Int64] = []
        try database().query("SELECT ROWID, url FROM mailboxes") { row in
            if Self.role(of: Self.folderName(url: row.text(1) ?? "")) == role { ids.append(row.int(0)) }
        }
        return ids
    }

    static let maxAttachmentBytes = 10 * 1024 * 1024
    static let maxAttachmentText = 50_000

    /// One attachment, by its position in `read`'s list: text files as text, anything else as
    /// base64 bytes. Partly downloaded emails keep attachments in an `Attachments` folder beside
    /// `Messages`, found by name among the files Mail wrote there.
    public func attachment(id: String, index: Int) throws -> JSONValue {
        guard let rowid = Int64(id), index >= 0 else { throw RelayError("Unknown message id.") }
        let mailbox = try locatorURL(rowid)
        guard let file = file(for: rowid, mailbox: mailbox), let data = try? Data(contentsOf: file),
            let email = EmailMessage.parse(emlx: data), email.attachmentNames.indices.contains(index)
        else { throw RelayError("That attachment isn’t on this Mac.") }
        guard !email.containsEmail else {
            throw RelayError(
                "This email has another email attached inside it, so Doorman won’t pass on its attachments.")
        }
        let name = email.attachmentNames[index]
        var mimeType = "application/octet-stream"
        var bytes: Data?
        if let attachment = EmailMessage.attachment(
            emlx: data, index: index, maxBytes: Self.maxAttachmentBytes)
        {
            mimeType = attachment.mimeType
            bytes = attachment.data
        } else if email.attachmentNames.filter({ $0 == name }).count == 1,
            let saved = Self.savedAttachment(named: name, rowid: rowid, beside: file),
            let size = try? saved.resourceValues(forKeys: [.fileSizeKey]).fileSize,
            size <= Self.maxAttachmentBytes
        {
            mimeType = UTType(filenameExtension: saved.pathExtension)?.preferredMIMEType ?? mimeType
            bytes = try? Data(contentsOf: saved)
        }
        guard let bytes, bytes.count <= Self.maxAttachmentBytes else {
            throw RelayError("That attachment isn’t downloaded on this Mac, or is larger than 10 MB.")
        }
        // The email's subject and sender travel with the file so redaction treats it as part of
        // the same email, strict if the email is a code message.
        let header = try self.header(id: id)
        var result: [String: JSONValue] = [
            "subject": .string(header.subject), "from": .string(header.sender),
            "email_id": .string(id), "index": .number(Double(index)), "name": .string(name),
            "mime_type": .string(mimeType), "size": .number(Double(bytes.count)),
        ]
        if mimeType.hasPrefix("text/") {
            let text = Excerpt.cut(String(decoding: bytes, as: UTF8.self), to: Self.maxAttachmentText)
            result["text"] = .string(text.text)
            result["text_truncated"] = .bool(text.cut)
        } else {
            result["data_base64"] = .string(bytes.base64EncodedString())
        }
        return .object(result)
    }

    private static func savedAttachment(named name: String, rowid: Int64, beside message: URL) -> URL? {
        let folder = message.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Attachments/\(rowid)")
        let files = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey])
        var match: URL?
        while let url = files?.nextObject() as? URL {
            guard url.lastPathComponent == name else { continue }
            guard match == nil else { return nil }
            match = url
        }
        return match
    }

    private func locatorURL(_ rowid: Int64) throws -> String {
        var url: String?
        try database().query(
            "SELECT mb.url FROM messages m JOIN mailboxes mb ON mb.ROWID = m.mailbox WHERE m.ROWID = ?1 AND m.deleted = 0",
            [.int(rowid)]
        ) { row in url = row.text(0) }
        guard let url else { throw RelayError("Unknown message id.") }
        return url
    }

    // MARK: Store

    private func body(for rowid: Int64, mailbox: String) -> EmailMessage? {
        guard let file = file(for: rowid, mailbox: mailbox), let data = try? Data(contentsOf: file) else {
            return nil
        }
        return EmailMessage.parse(emlx: data)
    }

    var store: URL? {
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let newest = versions.compactMap { name in
            name.hasPrefix("V") ? Int(name.dropFirst()).map { (version: $0, name: name) } : nil
        }.max { $0.version < $1.version }
        return newest.map { root.appending(path: $0.name) }
    }

    private func database() throws -> ReadOnlyDatabase {
        guard let store else { throw RelayError("Mail isn’t set up on this Mac.") }
        return try ReadOnlyDatabase(path: store.appending(path: "MailData/Envelope Index").path)
    }

    /// Mail files a message at `<account>/<mailbox>.mbox/<store id>/Data/<digits>/Messages/<row
    /// id>.emlx`, where the digits are those of `rowid / 1000`, reversed. Messages it has only
    /// partly downloaded end in `.partial.emlx`. A full index of the store is the fallback, rebuilt
    /// at most once a minute.
    func file(for rowid: Int64, mailbox: String) -> URL? {
        guard let store, rowid > 0 else { return nil }
        let direct = Self.candidates(rowid: rowid, mailbox: mailbox, store: store).filter {
            FileManager.default.fileExists(atPath: $0.path)
        }
        if !direct.isEmpty { return direct.count == 1 ? direct.first : nil }

        let (known, stale) = files.withLock {
            ($0.paths[rowid], $0.store != store || Date.now.timeIntervalSince($0.builtAt) > 60)
        }
        if !stale { return verifiedFallback(known, rowid: rowid) }
        var index: [Int64: URL] = [:]
        var ambiguous = Set<Int64>()
        let enumerator = FileManager.default.enumerator(at: store, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            let name = url.lastPathComponent
            guard name.hasSuffix(".emlx"), let id = Int64(name.prefix { $0.isNumber }), id > 0,
                name == "\(id).emlx" || name == "\(id).partial.emlx", !ambiguous.contains(id)
            else { continue }
            if index.removeValue(forKey: id) != nil {
                ambiguous.insert(id)
            } else {
                index[id] = url
            }
        }
        files.withLock { $0 = FileIndex(store: store, paths: index, builtAt: .now) }
        return verifiedFallback(index[rowid], rowid: rowid)
    }

    // A row number outside the expected mailbox is not enough to identify a message.
    private func verifiedFallback(_ file: URL?, rowid: Int64) -> URL? {
        guard let file else { return nil }
        var expected: String?
        do {
            try database().query(
                """
                SELECT g.message_id_header FROM messages m
                JOIN message_global_data g ON g.ROWID = m.global_message_id
                WHERE m.ROWID = ?1 AND m.deleted = 0
                """, [.int(rowid)]
            ) { expected = $0.text(0) }
        } catch { return nil }
        guard let expected, !expected.isEmpty,
            let data = try? Data(contentsOf: file, options: .mappedIfSafe),
            let actual = EmailMessage.messageID(emlx: data),
            actual == expected || actual == "<\(expected)>"
        else { return nil }
        return file
    }

    static func candidates(rowid: Int64, mailbox: String, store: URL?) -> [URL] {
        guard let store, let url = URL(string: mailbox), let account = url.host(), !account.contains("/"),
            rowid > 0
        else { return [] }
        let components = url.pathComponents.dropFirst()
        guard !components.isEmpty, !components.contains(where: { $0 == ".." || $0 == "." }) else { return [] }
        let mbox = components.reduce(store.appending(path: account)) { $0.appending(path: "\($1).mbox") }
        let digits = String(rowid / 1000).reversed().map(String.init)
        let messages = (rowid < 1000 ? ["Data"] : ["Data"] + digits).joined(separator: "/") + "/Messages"
        let stores = (try? FileManager.default.contentsOfDirectory(atPath: mbox.path)) ?? []
        return stores.filter { UUID(uuidString: $0) != nil }.flatMap { id in
            ["\(rowid).emlx", "\(rowid).partial.emlx"].map {
                mbox.appending(path: "\(id)/\(messages)/\($0)")
            }
        }
    }

    private func recipientAddresses(_ db: ReadOnlyDatabase, message: Int64, type: Int64) throws -> [String] {
        var addresses: [String] = []
        try db.query(
            "SELECT a.address FROM recipients r JOIN addresses a ON a.ROWID = r.address WHERE r.message = ?1 AND r.type = ?2",
            [.int(message), .int(type)]
        ) { row in addresses.append(row.text(0) ?? "") }
        return addresses
    }

    private func recipients(_ db: ReadOnlyDatabase, message: Int64, type: Int64) throws -> [String] {
        var people: [String] = []
        try db.query(
            """
            SELECT a.address, a.comment FROM recipients r JOIN addresses a ON a.ROWID = r.address
            WHERE r.message = ?1 AND r.type = ?2 ORDER BY r.position LIMIT 100
            """,
            [.int(message), .int(type)]
        ) { row in people.append(Self.person(address: row.text(0), name: row.text(1))) }
        return people
    }

    // MARK: Helpers

    static func folderName(url: String) -> String {
        guard let parsed = URL(string: url) else { return "" }
        return parsed.pathComponents.dropFirst().joined(separator: "/")
    }

    /// Only top-level folders have roles, so a folder like “Clients/Drafts” is never taken for Drafts.
    static func role(of name: String) -> String? {
        guard !name.contains("/") else { return nil }
        return switch name.lowercased() {
        case "inbox": "inbox"
        case "sent messages", "sent", "sent items", "sent mail": "sent"
        case "drafts": "drafts"
        case "deleted messages", "trash", "deleted items": "trash"
        case "junk", "spam", "junk e-mail": "junk"
        case "archive": "archive"
        default: nil
        }
    }

    private static func person(address: String?, name: String?) -> String {
        switch (name?.isEmpty == false ? name : nil, address) {
        case let (name?, address?): "\(name) <\(address)>"
        case let (nil, address?): address
        case let (name?, nil): name
        default: ""
        }
    }

    private static func likePattern(_ value: String?) -> ReadOnlyDatabase.Value {
        guard let value, !value.isEmpty else { return .null }
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        return .text("%\(escaped)%")
    }

    private static func unixSeconds(day: String?) -> Int64? {
        guard let day, let date = try? Date(day, strategy: .iso8601.year().month().day()) else { return nil }
        return Int64(exactly: date.timeIntervalSince1970.rounded())
    }

    /// Position in the newest-first order. Row id breaks ties between messages from the same second.
    private struct Cursor: CustomStringConvertible {
        let date: Int64, rowid: Int64

        init(date: Int64, rowid: Int64) {
            self.date = date
            self.rowid = rowid
        }

        init(_ value: String?) {
            let parts = value?.split(separator: ":").compactMap { Int64($0) } ?? []
            self.init(date: parts.count == 2 ? parts[0] : .max, rowid: parts.count == 2 ? parts[1] : .max)
        }

        var description: String { "\(date):\(rowid)" }
    }
}
