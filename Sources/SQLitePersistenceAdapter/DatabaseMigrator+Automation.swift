extension DatabaseMigrator {
    static func migration19(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(migration19SQL)
        }
    }

    static let migration19SQL = """
    CREATE TABLE cockpit_inbox_events (
        id TEXT PRIMARY KEY, kind TEXT NOT NULL, status TEXT NOT NULL,
        project_id TEXT, session_id TEXT, schedule_id TEXT, question_id TEXT,
        title TEXT NOT NULL, body TEXT NOT NULL, updated_at REAL NOT NULL,
        revision INTEGER NOT NULL, payload TEXT NOT NULL
    );
    CREATE TABLE cockpit_inbox_dispositions (
        event_id TEXT PRIMARY KEY REFERENCES cockpit_inbox_events(id) ON DELETE CASCADE,
        visibility TEXT NOT NULL, read_at REAL, snoozed_until REAL,
        revision INTEGER NOT NULL, payload TEXT NOT NULL
    );
    CREATE INDEX cockpit_inbox_updated ON cockpit_inbox_events(updated_at DESC, id);
    CREATE INDEX cockpit_inbox_question ON cockpit_inbox_events(question_id, session_id);
    CREATE TABLE cockpit_inbox_tombstones (id TEXT PRIMARY KEY, revision INTEGER NOT NULL);
    CREATE TABLE cockpit_schedules (
        id TEXT PRIMARY KEY, revision INTEGER NOT NULL, status TEXT NOT NULL,
        next_run_at REAL, updated_at REAL NOT NULL, payload TEXT NOT NULL
    );
    CREATE INDEX cockpit_schedule_due ON cockpit_schedules(status, next_run_at);
    CREATE TABLE cockpit_scheduled_runs (
        id TEXT PRIMARY KEY, schedule_id TEXT NOT NULL REFERENCES cockpit_schedules(id),
        schedule_revision INTEGER NOT NULL, status TEXT NOT NULL,
        scheduled_at REAL NOT NULL, updated_at REAL NOT NULL,
        revision INTEGER NOT NULL, payload TEXT NOT NULL
    );
    CREATE INDEX cockpit_runs_status ON cockpit_scheduled_runs(status, updated_at);
    CREATE INDEX cockpit_runs_schedule ON cockpit_scheduled_runs(schedule_id, scheduled_at DESC);
    CREATE TABLE cockpit_scheduler_lease (
        singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
        owner TEXT NOT NULL, expires_at REAL NOT NULL
    );
    CREATE TABLE cockpit_native_instructions (
        receipt_id TEXT PRIMARY KEY, intent_id TEXT NOT NULL UNIQUE,
        phase TEXT NOT NULL, queued_at REAL NOT NULL, revision INTEGER NOT NULL CHECK(revision >= 0),
        receipt_payload TEXT NOT NULL, body TEXT NOT NULL, sender_identifier TEXT NOT NULL
    );
    CREATE INDEX cockpit_native_queue ON cockpit_native_instructions(phase, queued_at, receipt_id);
    CREATE INDEX cockpit_native_recent ON cockpit_native_instructions(queued_at DESC, receipt_id DESC);
    PRAGMA user_version = 19;
    """

    /// The newest-first inbox order (`max` of event and disposition `updatedAt`) reads both
    /// candidates from these indexes instead of parsing every payload (7.11.2026: 236 ms against
    /// 1.6 ms over 20k entries). Expression indexes keep older builds' positional inserts valid.
    static func migration24(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(migration24SQL)
        }
    }

    static let migration24SQL = """
    CREATE INDEX IF NOT EXISTS cockpit_inbox_events_changed
        ON cockpit_inbox_events(json_extract(payload, '$.updatedAt') DESC, id);
    CREATE INDEX IF NOT EXISTS cockpit_inbox_dispositions_changed
        ON cockpit_inbox_dispositions(json_extract(payload, '$.updatedAt') DESC, event_id);
    PRAGMA user_version = 24;
    """

    /// Indexes for the three hot reads of the 1910 sample (13.11.2026, real database copy):
    /// the native admission count parsed every accepted receipt's JSON (0.18–1 s), inactivity
    /// candidates walked every entry older than 48 h (160 ms) and the visible inbox filters scanned
    /// all dispositions (24 ms). The partial indexes repeat the queries' own terms verbatim
    /// (`NativeInstructionStore` filters, `InboxStore.inactivityCandidates`) so the planner can use
    /// them; `DatabaseMigration25Tests` pins the plans, because a drift silently falls back to a scan.
    static func migration25(_ connection: SQLiteConnection) throws {
        try connection.transaction {
            try connection.execute(migration25SQL)
        }
    }

    static let migration25SQL = """
    CREATE INDEX IF NOT EXISTS cockpit_native_open_goals
        ON cockpit_native_instructions(phase, queued_at, receipt_id)
        WHERE json_extract(receipt_payload, '$.goalRequest') IS NOT NULL
        AND json_extract(receipt_payload, '$.goalObservation') IS NULL;
    CREATE INDEX IF NOT EXISTS cockpit_inbox_inactivity ON cockpit_inbox_events(updated_at)
        WHERE status IN ('waiting', 'working', 'unknown')
        AND (kind = 'decision' OR id LIKE 'work-package|%' OR id LIKE 'lead-handback|%');
    CREATE INDEX IF NOT EXISTS cockpit_inbox_visibility ON cockpit_inbox_dispositions(visibility, snoozed_until);
    PRAGMA user_version = 25;
    """
}
