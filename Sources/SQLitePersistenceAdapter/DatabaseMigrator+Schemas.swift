extension DatabaseMigrator {
    static let version1Schema = """
    CREATE TABLE projects (
        id TEXT PRIMARY KEY NOT NULL,
        name TEXT NOT NULL,
        canonical_path TEXT NOT NULL UNIQUE,
        group_name TEXT,
        sort_order INTEGER NOT NULL
    );
    CREATE TABLE session_references (
        id TEXT PRIMARY KEY NOT NULL,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        account_id TEXT NOT NULL,
        thread_id TEXT,
        name TEXT NOT NULL,
        model TEXT,
        reasoning TEXT,
        updated_at REAL NOT NULL
    );
    CREATE TABLE window_layouts (
        id TEXT PRIMARY KEY NOT NULL,
        sidebar_mode TEXT NOT NULL,
        focused_session_id TEXT,
        origin_x REAL NOT NULL,
        origin_y REAL NOT NULL,
        width REAL NOT NULL,
        height REAL NOT NULL
    );
    """

    static let version4Schema = """
    CREATE TABLE account_profiles (
        id TEXT PRIMARY KEY NOT NULL,
        alias TEXT NOT NULL,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL
    );
    """

    static let version12Schema = """
    CREATE TABLE IF NOT EXISTS workspace_tiles (
        id TEXT PRIMARY KEY NOT NULL,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        session_id TEXT REFERENCES session_references(id) ON DELETE SET NULL,
        visibility TEXT NOT NULL CHECK (visibility IN ('visible', 'closed')),
        sort_order INTEGER NOT NULL,
        updated_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS workspace_tiles_project_order
        ON workspace_tiles(project_id, sort_order, updated_at);
    """

    static let version14Schema = """
    CREATE TABLE orchestration_state (
        singleton_id INTEGER PRIMARY KEY NOT NULL CHECK (singleton_id = 1),
        revision INTEGER NOT NULL CHECK (revision > 0),
        payload TEXT NOT NULL,
        updated_at REAL NOT NULL
    );
    """
}
