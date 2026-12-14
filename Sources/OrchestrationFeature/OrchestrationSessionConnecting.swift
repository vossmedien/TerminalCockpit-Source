import CoreDomain
import Foundation

public struct OrchestrationTerminalConnection: Sendable {
    public let arguments: [String]
    public let environment: [String: String]
    public let runtimeIdentifier: String
    public let preservesSessionOnDetach: Bool

    public init(
        arguments: [String], environment: [String: String], runtimeIdentifier: String,
        preservesSessionOnDetach: Bool = false,
    ) {
        self.arguments = arguments
        self.environment = environment
        self.runtimeIdentifier = runtimeIdentifier
        self.preservesSessionOnDetach = preservesSessionOnDetach
    }
}

/// Carries the coordinator's original storage through runtime routing, independently of terminals.
public protocol OrchestrationCoordinatorHistoryBinding: Sendable {
    func bindCoordinatorHistory(accountID: AccountID, historyAccountID: AccountID) async throws
    func bindCoordinatorHistory(
        accountID: AccountID, historyAccountID: AccountID, authorize: @Sendable () async throws -> Void,
    ) async throws
}

public protocol OrchestrationPermissionUpdating: Sendable {
    func updatePermissions(
        for context: OrchestrationSessionContext, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> OrchestrationSessionContext
    func updateCoordinatorPermissions(
        accountID: AccountID, threadID: String, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws
    func configureCoordinatorPermissions(
        accountID: AccountID, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws
    /// Clears or sets Codex's service tier on the already registered coordinator writer.
    /// Implementations must never resolve, resume, or replace that writer.
    func updateCoordinatorFastMode(
        accountID: AccountID, threadID: String, enabled: Bool,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws
}

public extension OrchestrationPermissionUpdating {
    func updatePermissions(
        for context: OrchestrationSessionContext, to permissions: SessionPermissionConfiguration,
    ) async throws -> OrchestrationSessionContext {
        try await updatePermissions(for: context, to: permissions, authorize: nil)
    }

    func updatePermissions(
        for _: OrchestrationSessionContext, to _: SessionPermissionConfiguration,
        authorize _: (@Sendable () async throws -> Void)?,
    ) async throws -> OrchestrationSessionContext {
        throw OrchestrationError.permissionUpdateUnsupported
    }

    func updateCoordinatorPermissions(
        accountID: AccountID, threadID: String, to permissions: SessionPermissionConfiguration,
    ) async throws {
        try await updateCoordinatorPermissions(
            accountID: accountID,
            threadID: threadID,
            to: permissions,
            authorize: nil,
        )
    }

    func updateCoordinatorPermissions(
        accountID _: AccountID, threadID _: String, to _: SessionPermissionConfiguration,
        authorize _: (@Sendable () async throws -> Void)?,
    ) async throws {
        throw OrchestrationError.permissionUpdateUnsupported
    }

    func configureCoordinatorPermissions(
        accountID: AccountID, to permissions: SessionPermissionConfiguration,
    ) async throws {
        try await configureCoordinatorPermissions(accountID: accountID, to: permissions, authorize: nil)
    }

    func configureCoordinatorPermissions(
        accountID _: AccountID, to _: SessionPermissionConfiguration,
        authorize _: (@Sendable () async throws -> Void)?,
    ) async throws {
        throw OrchestrationError.permissionUpdateUnsupported
    }

    func updateCoordinatorFastMode(
        accountID _: AccountID, threadID _: String, enabled _: Bool,
        authorize _: (@Sendable () async throws -> Void)?,
    ) async throws {
        throw OrchestrationError.permissionUpdateUnsupported
    }
}

public protocol OrchestrationSessionConnecting: OrchestrationCoordinatorHistoryBinding,
    OrchestrationPermissionUpdating {
    var neutralDirectory: URL { get }
    func attach(context: OrchestrationSessionContext) async throws -> OrchestrationSessionContext
    func attach(
        context: OrchestrationSessionContext, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionContext
    /// Rejoins only an original loaded writer with its durable role proof; never creates a backend.
    func attach(
        context: OrchestrationSessionContext, existingRetainedOnly: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionContext
    func updateModel(
        for context: OrchestrationSessionContext,
        to selection: OrchestrationModelSelection,
        interruptActiveTurn: Bool,
    ) async throws -> OrchestrationSessionContext
    func updateModel(
        for context: OrchestrationSessionContext, to selection: OrchestrationModelSelection,
        interruptActiveTurn: Bool, authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> OrchestrationSessionContext
    /// Codex's Fast mode (service tier "priority") for the thread's next turns, without a restart.
    func updateFastMode(for context: OrchestrationSessionContext, enabled: Bool) async throws
    func terminalConnection(accountID: AccountID) async throws -> OrchestrationTerminalConnection
    func terminalConnection(accountID: AccountID, sessionID: SessionID) async throws -> OrchestrationTerminalConnection
    func terminalConnection(
        accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID,
    ) async throws -> OrchestrationTerminalConnection
    /// Adopts only an already-running session server. `nil` means that no exact retained
    /// backend was proven; implementations must not start one as a fallback.
    func existingTerminalConnection(
        accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID,
    ) async throws -> OrchestrationTerminalConnection?
    /// Reads one loaded original worker only; nil never permits a new backend, thread or input.
    func existingWorkerLaunchProof(
        accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID, threadID: String?,
    ) async throws -> OrchestrationExistingLaunchProof?
    /// Restores only the proven existing writer, with its original configuration and renewable authority.
    /// This may resume that thread; it never starts a backend, sends a brief or changes a Goal.
    func restoreExistingWorkerLaunch(
        proof: OrchestrationExistingLaunchProof, context: OrchestrationSessionContext,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationExistingLaunchProof?
    /// Reads or reactivates one Goal only through an already running original backend. `nil`
    /// means that no exact retained backend was proven; implementations must not cold-start one.
    func existingRetainedGoalLease(
        accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID, threadID: String,
    ) async throws -> OrchestrationRetainedGoalLease?
    func closeCoordinator(accountID: AccountID) async throws
    /// Proves and resumes only the stored native coordinator; never starts a thread or a turn.
    func restoreCoordinatorThread(
        accountID: AccountID, threadID: String, permissions: SessionPermissionConfiguration,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws
    func shutdown() async
}

public extension OrchestrationSessionConnecting {
    func attach(
        context: OrchestrationSessionContext, existingRetainedOnly: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionContext {
        guard !existingRetainedOnly else { throw OrchestrationError.unavailable }
        return try await attach(context: context, authorize: authorize)
    }

    func attach(
        context _: OrchestrationSessionContext, authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionContext {
        throw OrchestrationError.unavailable
    }

    func existingTerminalConnection(
        accountID _: AccountID, sessionID _: SessionID, historyAccountID _: AccountID,
    ) async throws -> OrchestrationTerminalConnection? {
        nil
    }

    func existingWorkerLaunchProof(
        accountID _: AccountID, sessionID _: SessionID, historyAccountID _: AccountID, threadID _: String?,
    ) async throws -> OrchestrationExistingLaunchProof? {
        nil
    }

    func restoreExistingWorkerLaunch(
        proof _: OrchestrationExistingLaunchProof, context _: OrchestrationSessionContext,
        authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationExistingLaunchProof? {
        nil
    }

    func existingRetainedGoalLease(
        accountID _: AccountID, sessionID _: SessionID, historyAccountID _: AccountID, threadID _: String,
    ) async throws -> OrchestrationRetainedGoalLease? {
        nil
    }

    func closeCoordinator(accountID _: AccountID) async throws {
        throw OrchestrationError.unavailable
    }

    func restoreCoordinatorThread(
        accountID _: AccountID, threadID _: String, permissions _: SessionPermissionConfiguration,
        authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws {
        throw OrchestrationError.notManaged
    }

    func updateModel(
        for _: OrchestrationSessionContext,
        to _: OrchestrationModelSelection,
        interruptActiveTurn _: Bool,
    ) async throws -> OrchestrationSessionContext {
        throw OrchestrationError.unavailable
    }

    func updateModel(
        for context: OrchestrationSessionContext, to selection: OrchestrationModelSelection,
        interruptActiveTurn: Bool, authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> OrchestrationSessionContext {
        guard authorize == nil else { throw OrchestrationError.unavailable }
        return try await updateModel(for: context, to: selection, interruptActiveTurn: interruptActiveTurn)
    }

    func updateFastMode(for _: OrchestrationSessionContext, enabled _: Bool) async throws {
        throw OrchestrationError.unavailable
    }

    func terminalConnection(
        accountID: AccountID,
        sessionID _: SessionID,
    ) async throws -> OrchestrationTerminalConnection {
        try await terminalConnection(accountID: accountID)
    }
}

public extension OrchestrationSessionConnecting {
    func terminalConnection(
        accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID,
    ) async throws -> OrchestrationTerminalConnection {
        guard historyAccountID == accountID else { throw OrchestrationError.unavailable }
        return try await terminalConnection(accountID: accountID, sessionID: sessionID)
    }

    func bindCoordinatorHistory(accountID: AccountID, historyAccountID: AccountID) async throws {
        guard accountID == historyAccountID else { throw OrchestrationError.unavailable }
    }
}

public extension OrchestrationCoordinatorHistoryBinding {
    /// A guarded call must never fall back to a legacy implementation that drops authority.
    func bindCoordinatorHistory(
        accountID _: AccountID, historyAccountID _: AccountID,
        authorize _: @Sendable () async throws -> Void,
    ) async throws {
        throw OrchestrationError.unavailable
    }
}
