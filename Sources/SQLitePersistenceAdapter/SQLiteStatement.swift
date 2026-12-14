import Foundation
import SQLite3

final class SQLiteStatement {
    private let handle: OpaquePointer
    private let connection: SQLiteConnection

    init(handle: OpaquePointer, connection: SQLiteConnection) {
        self.handle = handle
        self.connection = connection
    }

    deinit {
        sqlite3_finalize(handle)
    }

    func bind(_ value: String?, at index: Int32) throws {
        let result: Int32 = if let value {
            sqlite3_bind_text(handle, index, value, -1, Self.transient)
        } else {
            sqlite3_bind_null(handle, index)
        }
        try check(result)
    }

    func bind(_ value: Int, at index: Int32) throws {
        try check(sqlite3_bind_int64(handle, index, Int64(value)))
    }

    func bindNullableInt(_ value: Int?, at index: Int32) throws {
        if let value {
            try bind(value, at: index)
        } else {
            try check(sqlite3_bind_null(handle, index))
        }
    }

    func bind(_ value: Double?, at index: Int32) throws {
        let result = value.map { sqlite3_bind_double(handle, index, $0) } ?? sqlite3_bind_null(handle, index)
        try check(result)
    }

    func run() throws {
        try check(sqlite3_step(handle), allowed: [SQLITE_DONE])
    }

    func next() throws -> Bool {
        let result = sqlite3_step(handle)
        if result == SQLITE_ROW {
            return true
        }
        try check(result, allowed: [SQLITE_DONE])
        return false
    }

    func text(at index: Int32) -> String? {
        guard sqlite3_column_type(handle, index) != SQLITE_NULL,
              let pointer = sqlite3_column_text(handle, index)
        else { return nil }
        return String(cString: pointer)
    }

    func integer(at index: Int32) -> Int {
        Int(sqlite3_column_int64(handle, index))
    }

    func nullableInteger(at index: Int32) -> Int? {
        guard sqlite3_column_type(handle, index) != SQLITE_NULL else { return nil }
        return integer(at: index)
    }

    func double(at index: Int32) -> Double? {
        guard sqlite3_column_type(handle, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(handle, index)
    }

    private func check(_ result: Int32, allowed: Set<Int32> = [SQLITE_OK]) throws {
        guard allowed.contains(result) else {
            throw SQLitePersistenceError.operationFailed(connection.errorMessage)
        }
    }

    private static var transient: sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }
}
