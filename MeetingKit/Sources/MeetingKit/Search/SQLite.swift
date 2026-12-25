import CSQLite
import Foundation

struct SQLiteError: Error, Equatable {
    var code: Int32
    var text: String
}

enum SQLValue: Equatable {
    case text(String), int(Int), real(Double), null
}

/// The few steps of SQLite's C interface the index needs. Used by one actor only.
final class SQLite {
    private var db: OpaquePointer?
    private var ready: [String: OpaquePointer] = [:]

    init(_ file: URL, readOnly: Bool = false) throws {
        let way = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let code = sqlite3_open_v2(file.path, &db, way | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK else {
            let error = failure(code)
            sqlite3_close_v2(db)
            throw error
        }
        sqlite3_busy_timeout(db, 10_000)
    }

    deinit {
        for statement in ready.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(db)
    }

    func run(_ sql: String, _ values: SQLValue...) throws { try each(sql, values) { _ in } }

    /// Calls `row` for every row. The statement is kept for the next time.
    func each(_ sql: String, _ values: [SQLValue], _ row: (Row) throws -> Void) throws {
        let statement = try prepared(sql)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        for (i, value) in values.enumerated() {
            let n = Int32(i + 1)
            let code = switch value {
            // SQLite copies the text (that is what -1 says), since it does not live long enough.
            case .text(let s): sqlite3_bind_text(statement, n, s, Int32(clamping: s.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .int(let v): sqlite3_bind_int64(statement, n, sqlite3_int64(v))
            case .real(let v): sqlite3_bind_double(statement, n, v)
            case .null: sqlite3_bind_null(statement, n)
            }
            guard code == SQLITE_OK else { throw failure(code) }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try row(Row(statement: statement))
            case SQLITE_DONE: return
            case let code: throw failure(code)
            }
        }
    }

    func rows<T>(_ sql: String, _ values: [SQLValue] = [], _ read: (Row) -> T) throws -> [T] {
        var out: [T] = []
        try each(sql, values) { out.append(read($0)) }
        return out
    }

    /// All of it or nothing. `work` is given this connection: Swift 6.2 takes a closure of the actor that
    /// brings it along itself for a data race.
    func together(_ work: (SQLite) throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try work(self)
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    struct Row {
        let statement: OpaquePointer?
        func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(statement, i)) }
        func real(_ i: Int32) -> Double { sqlite3_column_double(statement, i) }
        func text(_ i: Int32) -> String {
            guard let p = sqlite3_column_text(statement, i) else { return "" }
            return String(decoding: UnsafeBufferPointer(start: p, count: Int(sqlite3_column_bytes(statement, i))), as: UTF8.self)
        }
    }

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let old = ready[sql] { return old }
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw failure(code) }
        ready[sql] = statement
        return statement
    }

    private func failure(_ code: Int32) -> SQLiteError {
        SQLiteError(code: code & 0xFF, text: db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "error \(code)")
    }
}
