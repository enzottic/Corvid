import CSQLite
import Foundation

struct SQLiteError: Error, CustomStringConvertible {
    let code: Int32
    let message: String

    var description: String { "SQLite error \(code): \(message)" }
}

/// A value to bind to a statement's `?` placeholder.
enum SQLValue {
    case null
    case int(Int)
    case double(Double)
    case text(String)
}

/// One connection to a SQLite database file. Not thread-safe: the actor that owns it is what keeps access serial.
final class SQLiteDatabase {
    private var handle: OpaquePointer?

    /// SQLite copies text bound with this before `bind` returns.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(path, &handle, flags, nil)
        guard status == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "can't open \(path)"
            sqlite3_close_v2(handle)
            handle = nil
            throw SQLiteError(code: status, message: message)
        }
        sqlite3_busy_timeout(handle, 5_000)
        // WAL keeps a write to one conversation from rewriting anything else and survives a crash mid-write.
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA synchronous = NORMAL")
        try execute("PRAGMA foreign_keys = ON")
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    /// Runs one or more statements that take no parameters and return no rows.
    func execute(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(handle, sql, nil, nil, &error)
        guard status == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? lastMessage
            sqlite3_free(error)
            throw SQLiteError(code: status, message: message)
        }
    }

    /// Runs a statement with parameters that returns no rows.
    func run(_ sql: String, _ values: [SQLValue] = []) throws {
        try withStatement(sql, values) { statement in
            let status = sqlite3_step(statement)
            guard status == SQLITE_DONE || status == SQLITE_ROW else { throw failure(status) }
        }
    }

    /// Runs a query and hands each row to `row`.
    func query(_ sql: String, _ values: [SQLValue] = [], row: (Row) throws -> Void) throws {
        try withStatement(sql, values) { statement in
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { return }
                guard status == SQLITE_ROW else { throw failure(status) }
                try row(Row(statement: statement))
            }
        }
    }

    /// Runs `body` in a transaction: all of its writes land, or none do.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    var userVersion: Int {
        get throws {
            var version = 0
            try query("PRAGMA user_version") { version = $0.int(0) ?? 0 }
            return version
        }
    }

    func setUserVersion(_ version: Int) throws {
        try execute("PRAGMA user_version = \(version)")
    }

    struct Row {
        fileprivate let statement: OpaquePointer?

        func isNull(_ column: Int32) -> Bool {
            sqlite3_column_type(statement, column) == SQLITE_NULL
        }

        func int(_ column: Int32) -> Int? {
            isNull(column) ? nil : Int(sqlite3_column_int64(statement, column))
        }

        func double(_ column: Int32) -> Double? {
            isNull(column) ? nil : sqlite3_column_double(statement, column)
        }

        func text(_ column: Int32) -> String? {
            guard let pointer = sqlite3_column_text(statement, column) else { return nil }
            return String(cString: pointer)
        }

        /// The column's text as bytes, without a round trip through `String`.
        func data(_ column: Int32) -> Data? {
            guard let pointer = sqlite3_column_blob(statement, column) else { return isNull(column) ? nil : Data() }
            return Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, column)))
        }
    }

    private func withStatement(_ sql: String, _ values: [SQLValue], _ body: (OpaquePointer?) throws -> Void) throws {
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard status == SQLITE_OK else { throw failure(status) }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let bound: Int32
            switch value {
            case .null: bound = sqlite3_bind_null(statement, index)
            case .int(let int): bound = sqlite3_bind_int64(statement, index, Int64(int))
            case .double(let double): bound = sqlite3_bind_double(statement, index, double)
            case .text(let text): bound = sqlite3_bind_text(statement, index, text, -1, Self.transient)
            }
            guard bound == SQLITE_OK else { throw failure(bound) }
        }
        try body(statement)
    }

    private var lastMessage: String { String(cString: sqlite3_errmsg(handle)) }

    private func failure(_ status: Int32) -> SQLiteError {
        SQLiteError(code: status, message: lastMessage)
    }
}
