extension DatabaseMigrator {
    static func migration21(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute("ALTER TABLE session_references ADD COLUMN history_account_id TEXT")
            try connection.execute("PRAGMA user_version = 21")
        }
    }
}
