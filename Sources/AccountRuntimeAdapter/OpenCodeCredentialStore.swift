import Foundation
import SQLite3

/// Reads the active OpenCode Console login from the CLI's own database. The database is
/// opened read-only with a short busy timeout; no migration, checkpoint or write happens.
enum OpenCodeCredentialStore {
    struct Credential {
        let token: String
    }

    static func access(home: URL, now: Date) -> Credential? {
        let database = home.appending(path: ".local/share/opencode/opencode.db", directoryHint: .notDirectory)
        guard FileManager.default.fileExists(atPath: database.path) else { return nil }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let handle else {
            if let handle {
                sqlite3_close(handle)
            }
            return nil
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 1500)
        if let credential = credentialRow(handle, now: now) {
            return credential
        }
        return controlAccountRow(handle, now: now)
    }

    private static func credentialRow(_ handle: OpaquePointer?, now: Date) -> Credential? {
        let sql = """
        SELECT value FROM credential
        WHERE integration_id = 'opencode' AND active = 1
        ORDER BY time_updated DESC LIMIT 1
        """
        guard let value = text(handle, sql: sql) else { return nil }
        guard let data = value.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "oauth",
              let token = object["access"] as? String, !token.isEmpty else { return nil }
        if let expires = (object["expires"] as? NSNumber)?.doubleValue, expires > 0,
           Date(timeIntervalSince1970: expires / 1000) <= now {
            return nil
        }
        if let metadata = object["metadata"] as? [String: Any],
           let server = metadata["server"] as? String, !trustedServer(server) {
            return nil
        }
        return Credential(token: token)
    }

    private static func controlAccountRow(_ handle: OpaquePointer?, now: Date) -> Credential? {
        let sql = """
        SELECT access_token, token_expiry, url FROM control_account
        WHERE active = 1 ORDER BY time_updated DESC LIMIT 1
        """
        guard let row = firstRow(handle, sql: sql),
              let token = row[0], !token.isEmpty else { return nil }
        if let expiry = row[1].flatMap(Double.init), expiry > 0 {
            let seconds = expiry > 10_000_000_000 ? expiry / 1000 : expiry
            guard Date(timeIntervalSince1970: seconds) > now else { return nil }
        }
        if let server = row[2], !trustedServer(server) {
            return nil
        }
        return Credential(token: token)
    }

    private static func trustedServer(_ value: String) -> Bool {
        guard let host = URL(string: value)?.host() else { return false }
        return host == "opencode.ai" || host.hasSuffix(".opencode.ai")
    }

    private static func text(_ handle: OpaquePointer?, sql: String) -> String? {
        firstRow(handle, sql: sql)?.first ?? nil
    }

    private static func firstRow(_ handle: OpaquePointer?, sql: String) -> [String?]? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        var values: [String?] = []
        for index in 0 ..< sqlite3_column_count(statement) {
            values.append(sqlite3_column_text(statement, index).map { String(cString: $0) })
        }
        return values
    }
}
