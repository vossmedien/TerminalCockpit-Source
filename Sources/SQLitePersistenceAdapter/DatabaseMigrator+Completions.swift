extension DatabaseMigrator {
    /// Worker completions and the task history of closed tiles, both outside the orchestration document.
    static func migration22(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(migration22SQL)
        }
    }

    static let migration22SQL = """
    CREATE TABLE IF NOT EXISTS cockpit_completions (
        id TEXT PRIMARY KEY NOT NULL, project_id TEXT, project_name TEXT NOT NULL,
        result TEXT NOT NULL, ended_at REAL NOT NULL, closed_at REAL NOT NULL, payload TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS cockpit_completions_recent ON cockpit_completions(ended_at DESC, id DESC);
    CREATE INDEX IF NOT EXISTS cockpit_completions_project ON cockpit_completions(project_id, ended_at DESC, id DESC);
    CREATE TABLE IF NOT EXISTS cockpit_task_history (
        task_id TEXT PRIMARY KEY NOT NULL, session_id TEXT, project_id TEXT,
        parked_at REAL NOT NULL, payload TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS cockpit_task_history_session ON cockpit_task_history(session_id);
    PRAGMA user_version = 22;
    """
}
