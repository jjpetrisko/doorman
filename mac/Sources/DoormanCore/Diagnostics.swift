import Foundation

/// Describes the shape of the Messages and Mail stores on this Mac: schemas, counts and decode
/// rates. Used while bringing up support for a macOS version. It reads no message content into
/// the report: only table and column names, numbers, and file-name patterns.
public enum Diagnostics {
    public static func report() -> JSONValue {
        .object([
            "macos": .string(ProcessInfo.processInfo.operatingSystemVersionString),
            "messages": messages(),
            "mail": mail(),
        ])
    }

    private static func messages() -> JSONValue {
        do {
            let db = try ReadOnlyDatabase(path: MessagesStore.defaultPath)
            var decoded = 0, archivedOnly = 0, sampled = 0
            try db.query(
                "SELECT text, attributedBody FROM message ORDER BY ROWID DESC LIMIT 2000"
            ) { row in
                sampled += 1
                guard row.text(0)?.isEmpty ?? true, let blob = row.data(1) else { return }
                archivedOnly += 1
                if Typedstream.messageText(from: blob) != nil { decoded += 1 }
            }
            return .object([
                "readable": .bool(true),
                "schema": try schema(
                    db, tables: ["message", "chat", "handle", "chat_message_join", "chat_handle_join"]),
                "sampled_messages": .number(Double(sampled)),
                "archived_only": .number(Double(archivedOnly)),
                "archived_decoded": .number(Double(decoded)),
            ])
        } catch {
            return .object(["readable": .bool(false), "error": .string(String(describing: error))])
        }
    }

    private static func mail() -> JSONValue {
        let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Mail")
        guard let versions = try? FileManager.default.contentsOfDirectory(atPath: root.path) else {
            return .object(["readable": .bool(false)])
        }
        let store = MailStore(root: root).store?.lastPathComponent
        var result: [String: JSONValue] = [
            "readable": .bool(true),
            "versions": .array(versions.sorted().map(JSONValue.string)),
        ]
        guard let store else { return .object(result) }
        let index = root.appending(path: "\(store)/MailData/Envelope Index").path
        if let db = try? ReadOnlyDatabase(path: index) {
            var tables: [String] = []
            try? db.query("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name") { row in
                if let name = row.text(0) { tables.append(name) }
            }
            result["envelope_tables"] = .array(tables.map(JSONValue.string))
            result["envelope_schema"] = try? schema(
                db,
                tables: tables.filter {
                    [
                        "messages", "subjects", "addresses", "mailboxes", "recipients",
                        "message_global_data", "summaries", "searchable_messages",
                    ].contains($0)
                })
            for table in ["messages", "mailboxes"] where tables.contains(table) {
                try? db.query("SELECT COUNT(*) FROM \(table)") { row in
                    result["\(table)_count"] = .number(Double(row.int(0)))
                }
            }
        } else {
            result["envelope_index"] = .string("unreadable")
        }
        if let db = try? ReadOnlyDatabase(path: index) {
            let mail = MailStore(root: root)
            var sampled = 0, located = 0
            var oldest = Int64.max, newest = Int64.min
            try? db.query(
                """
                SELECT m.ROWID, mb.url, m.date_received FROM messages m JOIN mailboxes mb ON mb.ROWID = m.mailbox
                WHERE m.deleted = 0 ORDER BY m.ROWID DESC LIMIT 500
                """
            ) { row in
                sampled += 1
                let candidates = MailStore.candidates(
                    rowid: row.int(0), mailbox: row.text(1) ?? "", store: mail.store)
                if candidates.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                    located += 1
                }
                oldest = min(oldest, row.int(2))
                newest = max(newest, row.int(2))
            }
            var lengths: [Int] = []
            try? db.query("SELECT length(summary) FROM summaries ORDER BY ROWID DESC LIMIT 2000") { row in
                lengths.append(Int(row.int(0)))
            }
            lengths.sort()
            if let longest = lengths.last {
                result["preview_lengths"] = .object([
                    "median": .number(Double(lengths[lengths.count / 2])),
                    "p90": .number(Double(lengths[lengths.count * 9 / 10])),
                    "max": .number(Double(longest)),
                    "at_max": .number(Double(lengths.filter { $0 == longest }.count)),
                ])
            }
            result["path_sampled"] = .number(Double(sampled))
            result["path_located"] = .number(Double(located))
            result["sample_date_years"] = .string(
                "\(Date(timeIntervalSince1970: TimeInterval(oldest)).formatted(.dateTime.year()))–"
                    + "\(Date(timeIntervalSince1970: TimeInterval(newest)).formatted(.dateTime.year()))")
        }
        var emlx = 0, partial = 0
        let enumerator = FileManager.default.enumerator(atPath: root.appending(path: store).path)
        while let path = enumerator?.nextObject() as? String, emlx + partial < 500_000 {
            if path.hasSuffix(".partial.emlx") { partial += 1 } else if path.hasSuffix(".emlx") { emlx += 1 }
        }
        result["emlx_files"] = .number(Double(emlx))
        result["partial_emlx_files"] = .number(Double(partial))
        return .object(result)
    }

    private static func schema(_ db: ReadOnlyDatabase, tables: [String]) throws -> JSONValue {
        var out: [String: JSONValue] = [:]
        for table in tables {
            var columns: [JSONValue] = []
            try db.query("SELECT name, type FROM pragma_table_info(?1)", [.text(table)]) { row in
                columns.append(.string("\(row.text(0) ?? "") \(row.text(1) ?? "")"))
            }
            out[table] = .array(columns)
        }
        return .object(out)
    }
}
