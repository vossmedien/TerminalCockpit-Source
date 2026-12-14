import CoreDomain
import Foundation
import PersistenceAPI

struct WorkspaceReader {
    let connection: SQLiteConnection

    func load() throws -> PersistedWorkspace {
        try PersistedWorkspace(
            projects: loadProjects(),
            sessions: loadSessions(),
            tiles: loadTiles(),
            windows: loadWindows(),
        )
    }

    private func loadProjects() throws -> [PersistedProject] {
        let sql = """
        SELECT id, name, canonical_path, group_name, sort_order, last_opened_at,
               sandbox_mode, approval_policy, computer_use_allowed_apps, kind
        FROM projects ORDER BY sort_order, name
        """
        let statement = try connection.prepare(sql)
        var result: [PersistedProject] = []
        while try statement.next() {
            try result.append(
                PersistedProject(
                    id: ProjectID(rawValue: uuid(statement.text(at: 0), field: "project.id")),
                    name: required(statement.text(at: 1), field: "project.name"),
                    canonicalPath: required(statement.text(at: 2), field: "project.path"),
                    groupName: statement.text(at: 3),
                    sortOrder: statement.integer(at: 4),
                    lastOpenedAt: statement.double(at: 5).map(Date.init(timeIntervalSince1970:)),
                    defaultPermissions: permissions(from: statement, sandboxIndex: 6, approvalIndex: 7),
                    computerUseAllowlist: allowlist(statement.text(at: 8)),
                    kind: statement.text(at: 9).flatMap(ProjectKind.init(rawValue:)) ?? .project,
                ),
            )
        }
        return result
    }

    private func loadSessions() throws -> [PersistedSessionReference] {
        let statement = try connection.prepare(Self.sessionQuery)
        var result: [PersistedSessionReference] = []
        while try statement.next() {
            try result.append(session(from: statement))
        }
        return result
    }

    private func loadWindows() throws -> [PersistedWindowLayout] {
        let statement = try connection.prepare(Self.windowQuery)
        var result: [PersistedWindowLayout] = []
        while try statement.next() {
            try result.append(window(from: statement))
        }
        return result
    }

    private func loadTiles() throws -> [PersistedWorkspaceTile] {
        let statement = try connection.prepare(Self.tileQuery)
        var result: [PersistedWorkspaceTile] = []
        while try statement.next() {
            let visibilityValue = try required(statement.text(at: 3), field: "tile.visibility")
            guard let visibility = PersistedWorkspaceTileVisibility(rawValue: visibilityValue) else {
                throw SQLitePersistenceError.corruptData(String(localized: "Ungültiger Kachelzustand", bundle: .main))
            }
            try result.append(PersistedWorkspaceTile(
                id: uuid(statement.text(at: 0), field: "tile.id"),
                projectID: ProjectID(rawValue: uuid(statement.text(at: 1), field: "tile.project")),
                sessionID: optionalUUID(statement.text(at: 2)).map(SessionID.init(rawValue:)),
                visibility: visibility,
                sortOrder: statement.integer(at: 4),
                updatedAt: Date(timeIntervalSince1970: statement.double(at: 5) ?? 0),
            ))
        }
        return result
    }
}

private extension WorkspaceReader {
    func session(from statement: SQLiteStatement) throws -> PersistedSessionReference {
        try PersistedSessionReference(
            id: SessionID(rawValue: uuid(statement.text(at: 0), field: "session.id")),
            projectID: ProjectID(rawValue: uuid(statement.text(at: 1), field: "session.project")),
            accountID: AccountID(rawValue: uuid(statement.text(at: 2), field: "session.account")),
            historyAccountID: optionalUUID(statement.text(at: 19)).map(AccountID.init(rawValue:)),
            threadID: statement.text(at: 3),
            name: required(statement.text(at: 4), field: "session.name"),
            model: statement.text(at: 5),
            reasoning: statement.text(at: 6),
            permissions: permissions(from: statement, sandboxIndex: 12, approvalIndex: 13),
            memory: memory(from: statement, scopeIndex: 14, rootIndex: 15, ownerIndex: 16),
            computerUsePolicy: .persisted(statement.text(at: 17)),
            workingDirectory: statement.text(at: 18),
            updatedAt: Date(timeIntervalSince1970: statement.double(at: 7) ?? 0),
            lastActivityAt: statement.double(at: 20).map(Date.init(timeIntervalSince1970:)),
            handoffOrigin: handoffOrigin(from: statement),
        )
    }

    func handoffOrigin(from statement: SQLiteStatement) throws -> PersistedHandoffOrigin? {
        guard let threadID = statement.text(at: 8) else { return nil }
        return try PersistedHandoffOrigin(
            threadID: threadID,
            accountID: AccountID(rawValue: uuid(statement.text(at: 9), field: "handoff.account")),
            sessionName: required(statement.text(at: 10), field: "handoff.session"),
            accountName: required(statement.text(at: 11), field: "handoff.account_name"),
        )
    }

    func window(from statement: SQLiteStatement) throws -> PersistedWindowLayout {
        let modeValue = try required(statement.text(at: 1), field: "window.sidebar_mode")
        guard let mode = PersistedSidebarMode(rawValue: modeValue) else {
            throw SQLitePersistenceError.corruptData(String(localized: "Ungültiger Sidebarzustand", bundle: .main))
        }
        return try PersistedWindowLayout(
            id: uuid(statement.text(at: 0), field: "window.id"),
            sidebarMode: mode,
            selectedProjectID: optionalUUID(statement.text(at: 2)).map(ProjectID.init(rawValue:)),
            focusedSessionID: optionalUUID(statement.text(at: 3)).map(SessionID.init(rawValue:)),
            originX: statement.double(at: 4) ?? 0,
            originY: statement.double(at: 5) ?? 0,
            width: statement.double(at: 6) ?? 0,
            height: statement.double(at: 7) ?? 0,
            sessionTileLayouts: tileLayouts(statement.text(at: 8)),
        )
    }

    func uuid(_ value: String?, field: String) throws -> UUID {
        guard let value, let uuid = UUID(uuidString: value) else {
            throw SQLitePersistenceError.corruptData(
                String(localized: "Ungültige UUID in \(field)", bundle: .main),
            )
        }
        return uuid
    }

    func optionalUUID(_ value: String?) throws -> UUID? {
        guard let value else { return nil }
        return try uuid(value, field: "optional UUID")
    }

    func required(_ value: String?, field: String) throws -> String {
        guard let value else {
            throw SQLitePersistenceError.corruptData(
                String(localized: "Fehlender Wert in \(field)", bundle: .main),
            )
        }
        return value
    }

    func permissions(
        from statement: SQLiteStatement,
        sandboxIndex: Int,
        approvalIndex: Int,
    ) -> SessionPermissionConfiguration {
        SessionPermissionConfiguration(
            sandboxMode: CodexSandboxMode.persisted(statement.text(at: Int32(sandboxIndex))),
            approvalPolicy: CodexApprovalPolicy.persisted(statement.text(at: Int32(approvalIndex))),
        )
    }

    func memory(
        from statement: SQLiteStatement,
        scopeIndex: Int32,
        rootIndex: Int32,
        ownerIndex: Int32,
    ) -> MemoryPackConfiguration {
        let ownerID = statement.text(at: ownerIndex)
            .flatMap(UUID.init(uuidString:))
            .map(AccountID.init(rawValue:))
        return MemoryPackConfiguration.persisted(
            scope: statement.text(at: scopeIndex),
            approvedRootPath: statement.text(at: rootIndex),
            ownerAccountID: ownerID,
        )
    }

    func allowlist(_ value: String?) -> ComputerUseProjectAllowlist {
        guard let value,
              let data = value.data(using: .utf8),
              let identifiers = try? JSONDecoder().decode([String].self, from: data)
        else { return .empty }
        return ComputerUseProjectAllowlist(applicationIdentifiers: identifiers)
    }

    func tileLayouts(_ value: String?) -> [PersistedSessionTileLayout] {
        guard let value,
              let data = value.data(using: .utf8),
              let layouts = try? JSONDecoder().decode([PersistedSessionTileLayout].self, from: data)
        else { return [] }
        return layouts
    }

    static let sessionQuery = """
    SELECT id, project_id, account_id, thread_id, name, model, reasoning, updated_at,
           handoff_source_thread_id, handoff_source_account_id,
           handoff_source_session_name, handoff_source_account_name, sandbox_mode, approval_policy,
           memory_scope, memory_root_path, memory_owner_account_id, computer_use_policy,
           working_directory, history_account_id, last_activity_at
    FROM session_references ORDER BY updated_at DESC
    """

    static let windowQuery = """
    SELECT id, sidebar_mode, selected_project_id, focused_session_id, origin_x, origin_y, width, height,
           session_tile_layouts
    FROM window_layouts ORDER BY id
    """

    static let tileQuery = """
    SELECT id, project_id, session_id, visibility, sort_order, updated_at
    FROM workspace_tiles ORDER BY sort_order, updated_at, id
    """
}
