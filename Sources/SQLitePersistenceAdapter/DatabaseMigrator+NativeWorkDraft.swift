extension DatabaseMigrator {
    static func migration20(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute("ALTER TABLE cockpit_native_instructions ADD COLUMN work_draft_payload TEXT")
            try connection.execute("PRAGMA user_version = 20")
        }
    }
}
