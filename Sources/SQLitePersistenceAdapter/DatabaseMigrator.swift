enum DatabaseMigrator {
    static let currentVersion = 25

    static func migrate(_ connection: SQLiteConnection) throws {
        try connection.execute("PRAGMA foreign_keys = ON")
        try connection.execute("PRAGMA journal_mode = WAL")
        let version = try userVersion(connection)
        for migration in migrationSteps() where version < migration.version {
            try migration.apply(connection)
        }
    }

    static func userVersion(_ connection: SQLiteConnection) throws -> Int {
        let statement = try connection.prepare("PRAGMA user_version")
        guard try statement.next() else { return 0 }
        return statement.integer(at: 0)
    }

    private static func migrationSteps() -> [(version: Int, apply: (SQLiteConnection) throws -> Void)] {
        [
            (1, migration1),
            (2, migration2),
            (3, migration3),
            (4, migration4),
            (5, migration5),
            (6, migration6),
            (7, migration7),
            (8, migration8),
            (9, migration9),
            (10, migration10),
            (11, migration11),
            (12, migration12),
            (13, migration13),
            (14, migration14),
            (15, migration15),
            (16, migration16),
            (17, migration17),
            (18, migration18),
            (19, migration19),
            (20, migration20),
            (21, migration21),
            (22, migration22),
            (23, migration23),
            (24, migration24),
            (25, migration25),
        ]
    }

    private static func migration1(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(Self.version1Schema)
            try connection.execute("PRAGMA user_version = 1")
        }
    }

    private static func migration2(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute("ALTER TABLE projects ADD COLUMN last_opened_at REAL")
            try connection.execute("PRAGMA user_version = 2")
        }
    }

    private static func migration3(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute("ALTER TABLE window_layouts ADD COLUMN selected_project_id TEXT")
            try connection.execute("PRAGMA user_version = 3")
        }
    }

    private static func migration4(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(Self.version4Schema)
            try connection.execute("PRAGMA user_version = 4")
        }
    }

    private static func migration5(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute("ALTER TABLE session_references ADD COLUMN handoff_source_thread_id TEXT")
            try connection.execute("ALTER TABLE session_references ADD COLUMN handoff_source_account_id TEXT")
            try connection.execute("ALTER TABLE session_references ADD COLUMN handoff_source_session_name TEXT")
            try connection.execute("ALTER TABLE session_references ADD COLUMN handoff_source_account_name TEXT")
            try connection.execute("PRAGMA user_version = 5")
        }
    }

    private static func migration6(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(
                "ALTER TABLE projects ADD COLUMN sandbox_mode TEXT NOT NULL DEFAULT 'workspace-write'",
            )
            try connection.execute(
                "ALTER TABLE projects ADD COLUMN approval_policy TEXT NOT NULL DEFAULT 'on-request'",
            )
            try connection.execute(
                "ALTER TABLE session_references ADD COLUMN sandbox_mode TEXT NOT NULL DEFAULT 'workspace-write'",
            )
            try connection.execute(
                "ALTER TABLE session_references ADD COLUMN approval_policy TEXT NOT NULL DEFAULT 'on-request'",
            )
            try connection.execute("PRAGMA user_version = 6")
        }
    }

    private static func migration7(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(
                "ALTER TABLE session_references ADD COLUMN memory_scope TEXT NOT NULL DEFAULT 'disabled'",
            )
            try connection.execute("ALTER TABLE session_references ADD COLUMN memory_root_path TEXT")
            try connection.execute("ALTER TABLE session_references ADD COLUMN memory_owner_account_id TEXT")
            try connection.execute("PRAGMA user_version = 7")
        }
    }

    private static func migration8(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(
                "ALTER TABLE session_references ADD COLUMN computer_use_policy TEXT NOT NULL DEFAULT 'off'",
            )
            try connection.execute("PRAGMA user_version = 8")
        }
    }

    private static func migration9(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(
                "ALTER TABLE projects ADD COLUMN computer_use_allowed_apps TEXT NOT NULL DEFAULT '[]'",
            )
            try connection.execute("PRAGMA user_version = 9")
        }
    }

    private static func migration10(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try LegacyPreviewDataCleanup.run(connection)
            try connection.execute("PRAGMA user_version = 10")
        }
    }

    private static func migration11(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(
                "ALTER TABLE window_layouts ADD COLUMN session_tile_layouts TEXT NOT NULL DEFAULT '[]'",
            )
            try connection.execute("PRAGMA user_version = 11")
        }
    }

    private static func migration12(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(Self.version12Schema)
            try connection.execute(
                """
                INSERT OR IGNORE INTO workspace_tiles
                    (id, project_id, session_id, visibility, sort_order, updated_at)
                SELECT id, project_id, id, 'visible', 0, updated_at
                FROM session_references
                """,
            )
            try connection.execute("PRAGMA user_version = 12")
        }
    }

    private static func migration13(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute("ALTER TABLE session_references ADD COLUMN working_directory TEXT")
            try connection.execute("PRAGMA user_version = 13")
        }
    }

    private static func migration14(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(Self.version14Schema)
            try connection.execute("PRAGMA user_version = 14")
        }
    }

    private static func migration15(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute("ALTER TABLE account_profiles ADD COLUMN usage_provider TEXT")
            try connection.execute("PRAGMA user_version = 15")
        }
    }

    private static func migration16(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(
                "ALTER TABLE account_profiles ADD COLUMN home_kind TEXT NOT NULL DEFAULT 'isolated'",
            )
            try connection.execute("PRAGMA user_version = 16")
        }
    }

    private static func migration17(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(
                "ALTER TABLE account_profiles ADD COLUMN work_reserve_percent INTEGER",
            )
            try connection.execute("PRAGMA user_version = 17")
        }
    }

    /// The hidden container of project-independent chats is a project row of its own kind; every
    /// earlier row is one of the user's projects.
    private static func migration18(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute("ALTER TABLE projects ADD COLUMN kind TEXT NOT NULL DEFAULT 'project'")
            try connection.execute("PRAGMA user_version = 18")
        }
    }
}
