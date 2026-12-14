import Foundation
import SQLite3

final class SQLiteConnection: @unchecked Sendable {
    private(set) var handle: OpaquePointer?

    init(url: URL, readOnly: Bool = false) throws {
        var database: OpaquePointer?
        let flags = readOnly
            ? SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
            : SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &database, flags, nil) == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? String(
                localized: "Unbekannter Fehler",
                bundle: .main,
            )
            sqlite3_close(database)
            throw SQLitePersistenceError.openFailed(message)
        }
        handle = database
        sqlite3_busy_timeout(database, 2000)
    }

    deinit {
        sqlite3_close(handle)
    }

    /// Changes whenever any connection commits to the database (`data_version` counts other
    /// connections' commits, `total_changes` this connection's own row changes).
    func changeStamp() throws -> [Int64] {
        let statement = try prepare("PRAGMA data_version")
        guard try statement.next() else { return [] }
        return [Int64(statement.integer(at: 0)), sqlite3_total_changes64(handle)]
    }

    func execute(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? errorMessage
            sqlite3_free(errorPointer)
            throw SQLitePersistenceError.operationFailed(message)
        }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SQLitePersistenceError.operationFailed(errorMessage)
        }
        return SQLiteStatement(handle: statement, connection: self)
    }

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

    func copyDatabase(to destination: SQLiteConnection) throws {
        guard let backup = sqlite3_backup_init(destination.handle, "main", handle, "main") else {
            throw SQLitePersistenceError.operationFailed(destination.errorMessage)
        }
        let result = sqlite3_backup_step(backup, -1)
        let finishResult = sqlite3_backup_finish(backup)
        guard result == SQLITE_DONE, finishResult == SQLITE_OK else {
            throw SQLitePersistenceError.operationFailed(destination.errorMessage)
        }
    }

    var errorMessage: String {
        handle.map { String(cString: sqlite3_errmsg($0)) } ?? String(
            localized: "Keine SQLite-Verbindung",
            bundle: .main,
        )
    }
}
