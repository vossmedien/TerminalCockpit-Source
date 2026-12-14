import Foundation

extension DatabaseMigrator {
    /// Adds the native chat activity beside the app record time. Older rows leave it NULL and read
    /// as `updatedAt`; the app fills it on the next restore or catalog refresh.
    static func migration23(_ connection: SQLiteConnection) throws {
        var hasColumn = false
        let statement = try connection.prepare("PRAGMA table_info(session_references)")
        while try statement.next() {
            if statement.text(at: 1) == "last_activity_at" {
                hasColumn = true
                break
            }
        }
        if !hasColumn {
            try connection.execute("ALTER TABLE session_references ADD COLUMN last_activity_at REAL")
        }
        try connection.execute("PRAGMA user_version = 23")
    }
}
