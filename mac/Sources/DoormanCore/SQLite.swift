import Foundation
import SQLite3

/// A read-only SQLite connection. `mode=ro` (never `immutable`) so reads stay correct while the
/// owning app keeps writing through its WAL.
final class ReadOnlyDatabase {
    enum Value {
        case int(Int64)
        case text(String)
        case null
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private let handle: OpaquePointer

    init(path: String) throws {
        var url = URLComponents()
        url.scheme = "file"
        url.path = path
        url.queryItems = [URLQueryItem(name: "mode", value: "ro")]
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        var opened: OpaquePointer?
        guard sqlite3_open_v2(url.string, &opened, flags, nil) == SQLITE_OK, let opened else {
            let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(opened)
            throw Failure(description: message)
        }
        handle = opened
        sqlite3_busy_timeout(handle, 2_000)
    }

    deinit {
        sqlite3_close(handle)
    }

    /// Runs `sql` with positional parameters, calling `row` for each result row.
    func query(_ sql: String, _ parameters: [Value] = [], row: (Row) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw Failure(description: String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        for (index, parameter) in parameters.enumerated() {
            let position = Int32(index + 1)
            switch parameter {
            case .int(let value): sqlite3_bind_int64(statement, position, value)
            case .text(let value): sqlite3_bind_text(statement, position, value, -1, transientDestructor)
            case .null: sqlite3_bind_null(statement, position)
            }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try row(Row(statement: statement))
            case SQLITE_DONE: return
            default: throw Failure(description: String(cString: sqlite3_errmsg(handle)))
            }
        }
    }

    struct Row {
        let statement: OpaquePointer?

        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }

        func text(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }

        func data(_ column: Int32) -> Data? {
            guard let bytes = sqlite3_column_blob(statement, column) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }
    }
}

/// SQLite copies the bound text before the call returns (C `SQLITE_TRANSIENT`).
private let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
