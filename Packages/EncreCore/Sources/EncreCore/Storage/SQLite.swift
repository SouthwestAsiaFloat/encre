import Foundation
import SQLite3

struct StorageError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum SQLValue {
    case integer(Int64)
    case text(String)
    case blob(Data)
    case date(Date)
    case real(Double)

    func bind(to statement: OpaquePointer, at index: Int32) -> Int32 {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        switch self {
        case .integer(let value):
            return sqlite3_bind_int64(statement, index, value)
        case .text(let string):
            return sqlite3_bind_text(statement, index, string, -1, transient)
        case .date(let date):
            return sqlite3_bind_double(statement, index, date.timeIntervalSince1970)
        case .real(let value):
            return sqlite3_bind_double(statement, index, value)
        case .blob(let data):
            return data.withUnsafeBytes { bytes in
                guard !bytes.isEmpty else { return sqlite3_bind_zeroblob(statement, index, 0) }
                return sqlite3_bind_blob64(statement, index, bytes.baseAddress, UInt64(bytes.count), transient)
            }
        }
    }
}

/// Only valid during the synchronous query callback.
struct SQLRow {
    let statement: OpaquePointer
    init(_ statement: OpaquePointer) { self.statement = statement }

    func integer(_ index: Int32) -> Int64 { sqlite3_column_int64(statement, index) }
    func real(_ index: Int32) -> Double { sqlite3_column_double(statement, index) }
    func date(_ index: Int32) -> Date { Date(timeIntervalSince1970: real(index)) }
    func isNull(_ index: Int32) -> Bool { sqlite3_column_type(statement, index) == SQLITE_NULL }
    func text(_ index: Int32) -> String {
        sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
    }
    func data(_ index: Int32) -> Data {
        guard let pointer = sqlite3_column_blob(statement, index) else { return Data() }
        return Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, index)))
    }
}

/// Only the owning CanvasStore actor accesses this connection.
final class Connection {
    private let handle: OpaquePointer
    var insertedID: Int64 { sqlite3_last_insert_rowid(handle) }
    var changed: Bool { sqlite3_changes(handle) > 0 }

    init(url: URL) throws {
        var pointer: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard result == SQLITE_OK, let pointer else {
            let message = pointer.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开数据库"
            sqlite3_close(pointer)
            throw StorageError(message)
        }
        handle = pointer
        sqlite3_busy_timeout(handle, 2_000)
    }

    deinit { sqlite3_close(handle) }

    func transaction<T>(_ body: (Connection) throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let result = try body(self)
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func run(_ sql: String, _ arguments: [SQLValue] = [], requireChange: Bool = false) throws {
        let _: [Void] = try query(sql, arguments) { _ in () }
        if requireChange && sqlite3_changes(handle) == 0 { throw StorageError("找不到指定的笔记或页面") }
    }

    func query<T>(
        _ sql: String, _ arguments: [SQLValue] = [],
        map: (OpaquePointer) throws -> T
    ) throws -> [T] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error() }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_parameter_count(stmt) == arguments.count else { throw StorageError("数据库参数数量错误") }
        for (i, argument) in arguments.enumerated() {
            guard argument.bind(to: stmt, at: Int32(i + 1)) == SQLITE_OK else { throw error() }
        }
        var rows = [T]()
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: rows.append(try map(stmt))
            case SQLITE_DONE: return rows
            default: throw error()
            }
        }
    }

    private func error() -> StorageError { StorageError(String(cString: sqlite3_errmsg(handle))) }
}
