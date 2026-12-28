import Foundation
import SQLite3

enum HistorySQLite {
    struct Failure: Error {
        let code: Int32
    }

    enum Value {
        case text(String), integer(Int64), real(Double), blob(Data), null

        static func text(_ value: String?) -> Self { value.map(Self.text) ?? .null }
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func text(_ index: Int32) -> String? {
            guard let bytes = sqlite3_column_text(statement, index) else { return nil }
            return String(decoding: UnsafeBufferPointer(
                start: bytes, count: Int(sqlite3_column_bytes(statement, index))
            ), as: UTF8.self)
        }

        func blob(_ index: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, index) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
        }

        func integer(_ index: Int32) -> Int64 { sqlite3_column_int64(statement, index) }
        func real(_ index: Int32) -> Double { sqlite3_column_double(statement, index) }
        func isNull(_ index: Int32) -> Bool { sqlite3_column_type(statement, index) == SQLITE_NULL }
        func date(_ index: Int32) -> Date { Date(timeIntervalSince1970: real(index)) }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    static func withReader<T>(_ file: URL, external: Bool = false, _ body: (OpaquePointer) throws -> T) throws -> T {
        var uri = file.absoluteString + "?mode=ro"
        if external {
            let fm = FileManager.default
            if fm.fileExists(atPath: file.path + "-wal") {
                // mode=ro 仍可能创建共享内存文件。只读已有索引，缺失时留待下轮。
                guard fm.fileExists(atPath: file.path + "-shm") else { throw Failure(code: SQLITE_CANTOPEN) }
                uri += "&readonly_shm=1"
            } else {
                uri += "&immutable=1"
            }
        }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try check(sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil))
        guard let db else { throw Failure(code: SQLITE_CANTOPEN) }
        sqlite3_busy_timeout(db, external ? 50 : 1000)
        return try body(db)
    }

    static func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw Failure(code: code) }
    }

    static func execute(_ db: OpaquePointer, _ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    static func transaction(_ db: OpaquePointer, _ body: () throws -> Void) throws -> Int {
        let before = sqlite3_total_changes64(db)
        try execute(db, "BEGIN IMMEDIATE")
        do {
            try body()
            try execute(db, "COMMIT")
            return Int(sqlite3_total_changes64(db) - before)
        } catch {
            try? execute(db, "ROLLBACK")
            throw error
        }
    }

    static func statement<T>(_ db: OpaquePointer, _ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
        guard let statement else { throw Failure(code: SQLITE_MISUSE) }
        return try body(statement)
    }

    static func bind(_ values: [Value], to statement: OpaquePointer) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let .text(text):
                try text.withCString { try check(sqlite3_bind_text64(
                    statement, index, $0, UInt64(text.utf8.count), transient, UInt8(SQLITE_UTF8)
                )) }
            case let .integer(number): try check(sqlite3_bind_int64(statement, index, number))
            case let .real(number): try check(sqlite3_bind_double(statement, index, number))
            case let .blob(data):
                try data.withUnsafeBytes {
                    try check(sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), transient))
                }
            case .null: try check(sqlite3_bind_null(statement, index))
            }
        }
    }

    static func run(_ statement: OpaquePointer, _ values: [Value]) throws {
        try bind(values, to: statement)
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE else { throw Failure(code: code) }
        try check(sqlite3_reset(statement))
    }

    static func run(_ db: OpaquePointer, _ sql: String, _ values: [Value]) throws {
        try statement(db, sql) { try run($0, values) }
    }

    static func query<T>(_ db: OpaquePointer, _ sql: String, _ values: [Value] = [],
                         _ read: (Row) throws -> T) throws -> [T] {
        try statement(db, sql) { statement in
            try bind(values, to: statement)
            var rows: [T] = []
            var code = sqlite3_step(statement)
            while code == SQLITE_ROW {
                rows.append(try read(Row(statement: statement)))
                code = sqlite3_step(statement)
            }
            guard code == SQLITE_DONE else { throw Failure(code: code) }
            return rows
        }
    }
}
