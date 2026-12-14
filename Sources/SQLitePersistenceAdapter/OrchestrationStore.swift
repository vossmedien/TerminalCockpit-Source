import CoreDomain
import Foundation
import PersistenceAPI

struct OrchestrationStore {
    /// 8 MiB since 26.10.2026: at 4 MiB the document filled again (1 035 tasks, 658 of them live
    /// tasks of closed tiles), and every save that grew it failed and paused the coordinator. Still a
    /// bound; the history table named in `OrchestrationState+Compaction` is the lasting fix.
    static let maximumPayloadBytes = 8 * 1024 * 1024

    let connection: SQLiteConnection
    /// Re-encodes only the parts changed since the previous save; without it the whole state is.
    var payloadEncoder: OrchestrationPayloadEncoder?

    /// The state decoded for one database revision; a save always writes a new revision (TC#89).
    struct Loaded {
        let revision: Int
        let state: OrchestrationState
    }

    /// Decodes the payload only when the stored revision differs from `cache`. Every writer
    /// commits the next revision with the payload, so an equal revision names the same bytes;
    /// a payload of 2 MiB took 0.1 s per decode while slots re-read it each pass.
    func load(reusing cache: inout Loaded?) throws -> OrchestrationState {
        if let cache, try storedRevision() == cache.revision {
            return cache.state
        }
        let state = try load()
        cache = .init(revision: state.revision, state: state)
        return state
    }

    func load() throws -> OrchestrationState {
        let statement = try connection.prepare(
            "SELECT revision, payload FROM orchestration_state WHERE singleton_id = 1",
        )
        guard try statement.next() else { return OrchestrationState() }
        let databaseRevision = statement.integer(at: 0)
        guard let payload = statement.text(at: 1), let data = payload.data(using: .utf8) else {
            throw OrchestrationPersistenceError.invalidPayload
        }
        try validatePayloadSize(data)

        let decoded: OrchestrationState
        do {
            decoded = try JSONDecoder().decode(OrchestrationState.self, from: data)
        } catch {
            throw OrchestrationPersistenceError.invalidPayload
        }
        guard decoded.revision == databaseRevision else {
            throw OrchestrationPersistenceError.stateRevisionMismatch(
                database: databaseRevision,
                payload: decoded.revision,
            )
        }
        return try decoded.bounded().prunedArchivedTasks()
    }

    func save(_ state: OrchestrationState) throws {
        let bounded = try state.bounded().prunedArchivedTasks()
        let data = try encode(bounded)
        try validatePayloadSize(data)
        guard let payload = String(data: data, encoding: .utf8) else {
            throw OrchestrationPersistenceError.invalidPayload
        }

        try connection.transaction {
            let currentRevision = try storedRevision()
            let expectedRevision = try nextRevision(after: currentRevision)
            guard bounded.revision == expectedRevision else {
                throw OrchestrationPersistenceError.revisionConflict(
                    expected: expectedRevision,
                    actual: bounded.revision,
                )
            }
            if let currentRevision {
                try update(from: currentRevision, to: expectedRevision, payload: payload)
            } else {
                try insert(revision: expectedRevision, payload: payload)
            }
        }
    }
}

private extension OrchestrationStore {
    func encode(_ state: OrchestrationState) throws -> Data {
        if let payloadEncoder {
            return try payloadEncoder.encode(state)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(state)
    }

    func storedRevision() throws -> Int? {
        let statement = try connection.prepare(
            "SELECT revision FROM orchestration_state WHERE singleton_id = 1",
        )
        return try statement.next() ? statement.integer(at: 0) : nil
    }

    func nextRevision(after current: Int?) throws -> Int {
        let (next, overflow) = (current ?? 0).addingReportingOverflow(1)
        guard !overflow else {
            throw OrchestrationPersistenceError.revisionOverflow
        }
        return next
    }

    func insert(revision: Int, payload: String) throws {
        let statement = try connection.prepare(
            "INSERT INTO orchestration_state (singleton_id, revision, payload, updated_at) VALUES (1, ?, ?, ?)",
        )
        try statement.bind(revision, at: 1)
        try statement.bind(payload, at: 2)
        try statement.bind(Date().timeIntervalSince1970, at: 3)
        try statement.run()
    }

    func update(from currentRevision: Int, to revision: Int, payload: String) throws {
        let statement = try connection.prepare(
            "UPDATE orchestration_state SET revision = ?, payload = ?, updated_at = ? "
                + "WHERE singleton_id = 1 AND revision = ?",
        )
        try statement.bind(revision, at: 1)
        try statement.bind(payload, at: 2)
        try statement.bind(Date().timeIntervalSince1970, at: 3)
        try statement.bind(currentRevision, at: 4)
        try statement.run()
        let changes = try connection.prepare("SELECT changes()")
        guard try changes.next(), changes.integer(at: 0) == 1 else {
            throw OrchestrationPersistenceError.revisionConflict(
                expected: currentRevision + 1,
                actual: revision,
            )
        }
    }

    func validatePayloadSize(_ data: Data) throws {
        guard data.count <= Self.maximumPayloadBytes else {
            throw OrchestrationPersistenceError.payloadExceedsLimit(
                bytes: data.count,
                limit: Self.maximumPayloadBytes,
            )
        }
    }
}
