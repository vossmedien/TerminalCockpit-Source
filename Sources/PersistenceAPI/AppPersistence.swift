import CoreDomain
import Foundation

public protocol AppPersistence: Sendable {
    func schemaVersion() async throws -> Int
    func loadWorkspace() async throws -> PersistedWorkspace
    func registerProject(
        _ project: PersistedProject, authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> PersistedProject
    func replaceWorkspace(_ workspace: PersistedWorkspace) async throws
    func replaceSessionReferences(_ sessions: [PersistedSessionReference]) async throws
    func replaceSessionReferences(
        _ sessions: [PersistedSessionReference],
        tiles: [PersistedWorkspaceTile],
    ) async throws
    func upsertWindowLayout(_ layout: PersistedWindowLayout) async throws
    func loadAccountProfiles() async throws -> [PersistedAccountProfile]
    func upsertAccountProfile(_ profile: PersistedAccountProfile) async throws
    func updateAccountWorkReserve(
        id: AccountID, remainingPercent: Int?, updatedAt: Date,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> PersistedAccountProfile
    func updateAccountWorkReserve(
        id: AccountID, remainingPercent: Int?, updatedAt: Date, schedule: AccountReserveScheduleGrant,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> PersistedAccountProfile
    func removeAccountProfile(_ accountID: AccountID) async throws
    func containsProject(_ projectID: ProjectID) async throws -> Bool
    func createBackup(at destinationURL: URL) async throws
    func restoreBackup(from sourceURL: URL) async throws
}

public enum ProjectRegistrationAuthorizationError: Error {
    case unsupported
}

public enum AccountReservePersistenceError: Error {
    case unsupported, profileNotFound, invalidPercentage
}

public extension AppPersistence {
    func updateAccountWorkReserve(
        id _: AccountID, remainingPercent _: Int?, updatedAt _: Date, schedule _: AccountReserveScheduleGrant,
        authorize _: @escaping @Sendable () throws -> Void,
    ) async throws -> PersistedAccountProfile {
        throw AccountReservePersistenceError.unsupported
    }

    func updateAccountWorkReserve(
        id _: AccountID, remainingPercent _: Int?, updatedAt _: Date,
        authorize _: @escaping @Sendable () throws -> Void,
    ) async throws -> PersistedAccountProfile {
        throw AccountReservePersistenceError.unsupported
    }

    /// A legacy store must not turn a guarded registration into an unchecked workspace replacement.
    func registerProject(
        _: PersistedProject, authorize _: @escaping @Sendable () throws -> Void,
    ) async throws -> PersistedProject {
        throw ProjectRegistrationAuthorizationError.unsupported
    }

    func replaceSessionReferences(
        _ sessions: [PersistedSessionReference],
        tiles: [PersistedWorkspaceTile],
    ) async throws {
        var workspace = try await loadWorkspace()
        workspace.sessions = sessions
        workspace.tiles = tiles
        try await replaceWorkspace(workspace)
    }
}
