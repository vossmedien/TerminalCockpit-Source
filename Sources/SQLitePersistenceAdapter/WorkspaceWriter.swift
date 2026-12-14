import Foundation
import PersistenceAPI

struct WorkspaceWriter {
    let connection: SQLiteConnection

    func replace(with workspace: PersistedWorkspace) throws {
        try connection.transaction {
            try connection.execute("DELETE FROM window_layouts")
            try connection.execute("DELETE FROM workspace_tiles")
            try connection.execute("DELETE FROM session_references")
            try connection.execute("DELETE FROM projects")
            for project in workspace.projects {
                try insert(project)
            }
            for session in workspace.sessions {
                try insert(session)
            }
            for tile in workspace.tiles {
                try insert(tile)
            }
            for window in workspace.windows {
                try insert(window)
            }
        }
    }

    func upsert(_ window: PersistedWindowLayout) throws {
        let statement = try connection.prepare(Self.windowUpsert)
        try bind(window, to: statement)
        try statement.run()
    }

    func replace(sessions: [PersistedSessionReference]) throws {
        try connection.transaction {
            try connection.execute("DELETE FROM workspace_tiles")
            try connection.execute("DELETE FROM session_references")
            for session in sessions {
                try insert(session)
            }
            for (index, session) in sessions.enumerated() {
                try insert(PersistedWorkspaceTile(
                    id: session.id.rawValue,
                    projectID: session.projectID,
                    sessionID: session.id,
                    sortOrder: index,
                    updatedAt: session.updatedAt,
                ))
            }
        }
    }

    func replace(
        sessions: [PersistedSessionReference],
        tiles: [PersistedWorkspaceTile],
    ) throws {
        try connection.transaction {
            try connection.execute("DELETE FROM workspace_tiles")
            try connection.execute("DELETE FROM session_references")
            for session in sessions {
                try insert(session)
            }
            for tile in tiles {
                try insert(tile)
            }
        }
    }

    func insert(_ project: PersistedProject) throws {
        let statement = try connection.prepare(Self.projectInsert)
        try statement.bind(project.id.rawValue.uuidString, at: 1)
        try statement.bind(project.name, at: 2)
        try statement.bind(project.canonicalPath, at: 3)
        try statement.bind(project.groupName, at: 4)
        try statement.bind(project.sortOrder, at: 5)
        try statement.bind(project.lastOpenedAt?.timeIntervalSince1970, at: 6)
        try statement.bind(project.defaultPermissions.sandboxMode.rawValue, at: 7)
        try statement.bind(project.defaultPermissions.approvalPolicy.rawValue, at: 8)
        let allowlist = try JSONEncoder().encode(project.computerUseAllowlist.applicationIdentifiers)
        guard let allowlistValue = String(bytes: allowlist, encoding: .utf8) else {
            throw SQLitePersistenceError.corruptData(String(
                localized: "Computer-Use-Allowlist ist nicht UTF-8-kodiert",
                bundle: .main,
            ))
        }
        try statement.bind(allowlistValue, at: 9)
        try statement.bind(project.kind.rawValue, at: 10)
        try statement.run()
    }

    private func insert(_ session: PersistedSessionReference) throws {
        let statement = try connection.prepare(Self.sessionInsert)
        try statement.bind(session.id.rawValue.uuidString, at: 1)
        try statement.bind(session.projectID.rawValue.uuidString, at: 2)
        try statement.bind(session.accountID.rawValue.uuidString, at: 3)
        try statement.bind(session.threadID, at: 4)
        try statement.bind(session.name, at: 5)
        try statement.bind(session.model, at: 6)
        try statement.bind(session.reasoning, at: 7)
        try statement.bind(session.updatedAt.timeIntervalSince1970, at: 8)
        try statement.bind(session.handoffOrigin?.threadID, at: 9)
        try statement.bind(session.handoffOrigin?.accountID.rawValue.uuidString, at: 10)
        try statement.bind(session.handoffOrigin?.sessionName, at: 11)
        try statement.bind(session.handoffOrigin?.accountName, at: 12)
        try statement.bind(session.permissions.sandboxMode.rawValue, at: 13)
        try statement.bind(session.permissions.approvalPolicy.rawValue, at: 14)
        try statement.bind(session.memory.scope.rawValue, at: 15)
        try statement.bind(session.memory.approvedRootPath, at: 16)
        try statement.bind(session.memory.ownerAccountID?.rawValue.uuidString, at: 17)
        try statement.bind(session.computerUsePolicy.rawValue, at: 18)
        try statement.bind(session.workingDirectory, at: 19)
        try statement.bind(session.historyAccountID?.rawValue.uuidString, at: 20)
        try statement.bind(session.lastActivityAt?.timeIntervalSince1970, at: 21)
        try statement.run()
    }

    private func insert(_ window: PersistedWindowLayout) throws {
        let statement = try connection.prepare(Self.windowInsert)
        try bind(window, to: statement)
        try statement.run()
    }

    private func insert(_ tile: PersistedWorkspaceTile) throws {
        let statement = try connection.prepare(Self.tileInsert)
        try statement.bind(tile.id.uuidString, at: 1)
        try statement.bind(tile.projectID.rawValue.uuidString, at: 2)
        try statement.bind(tile.sessionID?.rawValue.uuidString, at: 3)
        try statement.bind(tile.visibility.rawValue, at: 4)
        try statement.bind(tile.sortOrder, at: 5)
        try statement.bind(tile.updatedAt.timeIntervalSince1970, at: 6)
        try statement.run()
    }

    private func bind(_ window: PersistedWindowLayout, to statement: SQLiteStatement) throws {
        try statement.bind(window.id.uuidString, at: 1)
        try statement.bind(window.sidebarMode.rawValue, at: 2)
        try statement.bind(window.selectedProjectID?.rawValue.uuidString, at: 3)
        try statement.bind(window.focusedSessionID?.rawValue.uuidString, at: 4)
        try statement.bind(window.originX, at: 5)
        try statement.bind(window.originY, at: 6)
        try statement.bind(window.width, at: 7)
        try statement.bind(window.height, at: 8)
        let tileLayouts = try JSONEncoder().encode(window.sessionTileLayouts)
        guard let tileLayoutsValue = String(bytes: tileLayouts, encoding: .utf8) else {
            throw SQLitePersistenceError.corruptData(String(
                localized: "Kachellayout ist nicht UTF-8-kodiert",
                bundle: .main,
            ))
        }
        try statement.bind(tileLayoutsValue, at: 9)
    }
}

private extension WorkspaceWriter {
    static let projectInsert = """
    INSERT INTO projects
        (id, name, canonical_path, group_name, sort_order, last_opened_at, sandbox_mode, approval_policy,
         computer_use_allowed_apps, kind)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    """

    static let sessionInsert = """
    INSERT INTO session_references
        (id, project_id, account_id, thread_id, name, model, reasoning, updated_at,
         handoff_source_thread_id, handoff_source_account_id,
         handoff_source_session_name, handoff_source_account_name, sandbox_mode, approval_policy,
         memory_scope, memory_root_path, memory_owner_account_id, computer_use_policy, working_directory,
         history_account_id, last_activity_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    """

    static let windowInsert = """
    INSERT INTO window_layouts
        (id, sidebar_mode, selected_project_id, focused_session_id, origin_x, origin_y, width, height,
         session_tile_layouts)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
    """

    static let windowUpsert = """
    INSERT INTO window_layouts
        (id, sidebar_mode, selected_project_id, focused_session_id, origin_x, origin_y, width, height,
         session_tile_layouts)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(id) DO UPDATE SET
        sidebar_mode = excluded.sidebar_mode,
        selected_project_id = excluded.selected_project_id,
        focused_session_id = excluded.focused_session_id,
        origin_x = excluded.origin_x,
        origin_y = excluded.origin_y,
        width = excluded.width,
        height = excluded.height,
        session_tile_layouts = excluded.session_tile_layouts
    """

    static let tileInsert = """
    INSERT INTO workspace_tiles
        (id, project_id, session_id, visibility, sort_order, updated_at)
    VALUES (?, ?, ?, ?, ?, ?)
    """
}
