import CoreDomain
import Foundation
import PersistenceAPI

public actor SQLiteAppPersistence: AppPersistence, OrchestrationPersistence {
    let databaseURL: URL
    let connection: SQLiteConnection
    var inboxPages = InboxPageCache()
    let orchestrationEncoder = OrchestrationPayloadEncoder()
    var loadedOrchestration: OrchestrationStore.Loaded?

    public init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: databaseURL.deletingLastPathComponent().path,
        )
        connection = try SQLiteConnection(url: databaseURL)
        // Native queued instructions must commit before any terminal byte is submitted.
        try connection.execute("PRAGMA synchronous = FULL")
        try connection.execute("PRAGMA fullfsync = ON")
        try DatabaseMigrator.migrate(connection)
        try Self.restrictDatabaseFamily(at: databaseURL)
    }

    public func schemaVersion() throws -> Int {
        try DatabaseMigrator.userVersion(connection)
    }

    public func loadWorkspace() throws -> PersistedWorkspace {
        try WorkspaceReader(connection: connection).load()
    }

    public func replaceWorkspace(_ workspace: PersistedWorkspace) throws {
        try WorkspaceWriter(connection: connection).replace(with: workspace)
        try Self.restrictDatabaseFamily(at: databaseURL)
    }

    public func replaceSessionReferences(_ sessions: [PersistedSessionReference]) throws {
        try WorkspaceWriter(connection: connection).replace(sessions: sessions)
        try Self.restrictDatabaseFamily(at: databaseURL)
    }

    public func replaceSessionReferences(
        _ sessions: [PersistedSessionReference],
        tiles: [PersistedWorkspaceTile],
    ) throws {
        try WorkspaceWriter(connection: connection).replace(sessions: sessions, tiles: tiles)
        try Self.restrictDatabaseFamily(at: databaseURL)
    }

    public func upsertWindowLayout(_ layout: PersistedWindowLayout) throws {
        try WorkspaceWriter(connection: connection).upsert(layout)
        try Self.restrictDatabaseFamily(at: databaseURL)
    }

    public func loadAccountProfiles() throws -> [PersistedAccountProfile] {
        try AccountProfileStore(connection: connection).load()
    }

    public func upsertAccountProfile(_ profile: PersistedAccountProfile) throws {
        try AccountProfileStore(connection: connection).upsert(profile)
        try Self.restrictDatabaseFamily(at: databaseURL)
    }

    public func removeAccountProfile(_ accountID: AccountID) throws {
        try AccountProfileStore(connection: connection).remove(accountID)
        try Self.restrictDatabaseFamily(at: databaseURL)
    }

    public func containsProject(_ projectID: ProjectID) throws -> Bool {
        let statement = try connection.prepare("SELECT 1 FROM projects WHERE id = ? LIMIT 1")
        try statement.bind(projectID.rawValue.uuidString, at: 1)
        return try statement.next()
    }

    public func loadOrchestration() throws -> OrchestrationState {
        try OrchestrationStore(connection: connection).load(reusing: &loadedOrchestration)
    }

    public func saveOrchestration(_ state: OrchestrationState) throws {
        try OrchestrationStore(connection: connection, payloadEncoder: orchestrationEncoder).save(state)
        try Self.restrictDatabaseFamily(at: databaseURL)
    }

    public func createBackup(at destinationURL: URL) throws {
        guard !FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw SQLitePersistenceError.backupAlreadyExists
        }
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        let destination = try SQLiteConnection(url: destinationURL)
        try connection.copyDatabase(to: destination)
        try destination.execute("PRAGMA journal_mode = DELETE")
        try Self.restrictPermissions(of: destinationURL)
    }

    public func restoreBackup(from sourceURL: URL) throws {
        // A backup copy writes through this connection without moving the change stamp or the revision.
        defer {
            inboxPages = InboxPageCache()
            loadedOrchestration = nil
        }
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw SQLitePersistenceError.backupMissing
        }
        let source = try SQLiteConnection(url: sourceURL, readOnly: true)
        let sourceVersion = try DatabaseMigrator.userVersion(source)
        guard sourceVersion <= DatabaseMigrator.currentVersion else {
            throw SQLitePersistenceError.backupNewerThanApp(sourceVersion)
        }
        try verifyIntegrity(of: source)
        try restoreWithSafetyCopy(source)
    }
}

private extension SQLiteAppPersistence {
    func verifyIntegrity(of source: SQLiteConnection) throws {
        let statement = try source.prepare("PRAGMA quick_check")
        guard try statement.next(), statement.text(at: 0) == "ok" else {
            throw SQLitePersistenceError.corruptData(String(
                localized: "SQLite quick_check ist fehlgeschlagen",
                bundle: .main,
            ))
        }
    }

    func restoreWithSafetyCopy(_ source: SQLiteConnection) throws {
        let safetyURL = FileManager.default.temporaryDirectory
            .appending(path: "terminal-cockpit-\(UUID().uuidString).sqlite")
        let safety = try SQLiteConnection(url: safetyURL)
        try connection.copyDatabase(to: safety)
        defer { try? FileManager.default.removeItem(at: safetyURL) }
        do {
            try source.copyDatabase(to: connection)
            try DatabaseMigrator.migrate(connection)
            try Self.restrictDatabaseFamily(at: databaseURL)
        } catch {
            try? safety.copyDatabase(to: connection)
            throw error
        }
    }

    static func restrictPermissions(of url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func restrictDatabaseFamily(at databaseURL: URL) throws {
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: databaseURL.path + suffix)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            try restrictPermissions(of: url)
        }
    }
}
