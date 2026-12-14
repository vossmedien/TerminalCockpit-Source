import CoreDomain
import Foundation

public struct CodexAccountRuntimeDescriptor: Equatable, Sendable {
    public let environment: [String: String]
    public let globalArguments: [String]

    public init(environment: [String: String], globalArguments: [String]) {
        self.environment = environment
        self.globalArguments = globalArguments
    }
}

public struct CodexCreatedSession: Equatable, Sendable {
    public let threadID: String
    public let name: String?
    public let workingDirectory: URL
    public let model: String?
    public let instructionSources: [String]
    public let nativeCoordinationStartup: CodexNativeCoordinationStartup?

    public init(
        threadID: String,
        name: String?,
        workingDirectory: URL,
        model: String?,
        instructionSources: [String] = [],
        nativeCoordinationStartup: CodexNativeCoordinationStartup? = nil,
    ) {
        self.threadID = threadID
        self.name = name
        self.workingDirectory = workingDirectory
        self.model = model
        self.instructionSources = instructionSources
        self.nativeCoordinationStartup = nativeCoordinationStartup
    }
}

/// Public feature-layer provenance for a native status-only Goal mutation.
public enum CodexGoalMutationOrigin: String, Equatable, Sendable {
    case user
    case automatic
}

public protocol CodexSessionCommanding: Sendable {
    var account: CodexAccountDescriptor { get }
    var runtime: CodexAccountRuntimeDescriptor { get }

    /// `developerInstructions`: the user's standing instruction, which a native start builds into the
    /// thread's opening context; nil for none.
    func startSession(
        workingDirectory: URL, model: String?, developerInstructions: String?,
    ) async throws -> CodexCreatedSession
    func startSession(
        workingDirectory: URL, model: String?, developerInstructions: String?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> CodexCreatedSession
    func sessionsForMaterialization(limit: Int) async throws -> [CodexSessionRecord]
    func forkSession(threadID: String, workingDirectory: URL, model: String?) async throws -> CodexCreatedSession
    func instructionSources(threadID: String, workingDirectory: URL) async throws -> [String]
    func renameSession(threadID: String, name: String) async throws
    func archiveSession(threadID: String) async throws
    func unarchiveSession(threadID: String) async throws
    func interruptActiveTurn(threadID: String) async throws -> Bool
    func interruptActiveTurn(
        threadID: String, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool
    func isTurnActive(threadID: String) async throws -> Bool
    func hasExactUserTurn(threadID: String, text: String) async throws -> Bool
    func readInjectedHandoffText(threadID: String) async throws -> String?
    func readHandoffContext(threadID: String, limits: CodexHandoffLimits) async throws -> CodexHandoffContext
    func readVisibleHistoryPage(
        threadID: String, cursor: CodexVisibleHistoryCursor?,
    ) async throws -> CodexVisibleHistoryPage
    func prepareExternalHandoff(
        existingThreadID: String?, workingDirectory: URL, envelope: CodexHandoffEnvelope,
    ) async throws -> String
    func prepareExternalHandoff(
        existingThreadID: String?, workingDirectory: URL, envelope: CodexHandoffEnvelope,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> String
    func injectHandoff(threadID: String, envelope: CodexHandoffEnvelope) async throws
    func injectHandoff(
        threadID: String, envelope: CodexHandoffEnvelope,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws
    func exportThreadTransfer(threadID: String) async throws -> CodexThreadTransferPackage
    func importThreadTransfer(_ package: CodexThreadTransferPackage) async throws
    func configureTransferredThread(threadID: String, model: String, reasoningEffort: String) async throws
    func configureTransferredThread(
        threadID: String, model: String, reasoningEffort: String,
        permissions: SessionPermissionConfiguration, configuration: Data,
    ) async throws
    func setThreadGoalStatus(threadID: String, status: CodexThreadGoalState) async throws
    func readThreadGoal(threadID: String) async throws -> CodexThreadGoalSnapshot?
    func resumePausedThreadGoal(
        threadID: String, origin: CodexGoalMutationOrigin,
    ) async throws -> Bool
    func resumePausedThreadGoal(
        threadID: String, origin: CodexGoalMutationOrigin,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool
    func resumePausedThreadGoal(
        threadID: String, expectedGoal: CodexThreadGoalSnapshot, origin: CodexGoalMutationOrigin,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool
    /// Pauses the explicitly selected native goal without replacing its objective or accounting.
    func pauseActiveThreadGoal(
        threadID: String, expectedGoal: CodexThreadGoalSnapshot,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool
    func pauseThreadForWorkReserve(threadID: String) async throws
    /// True only when this call paused the thread's active goal; an absent, user-paused or finished
    /// goal stays untouched, while an active turn is interrupted either way.
    @discardableResult
    func pauseThreadForWorkReserve(
        threadID: String, authorize: @Sendable () async throws -> Void,
    ) async throws -> Bool
}

public enum CodexInstructionSourceError: Error, Sendable {
    case runtimeUnavailable
}

public extension CodexSessionCommanding {
    func interruptActiveTurn(
        threadID _: String, authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        throw CodexThreadTransferError.unavailable
    }

    func readVisibleHistoryPage(
        threadID _: String, cursor _: CodexVisibleHistoryCursor?,
    ) async throws -> CodexVisibleHistoryPage {
        throw CodexVisibleHistoryError.unavailable
    }

    func resumePausedThreadGoal(
        threadID _: String, expectedGoal _: CodexThreadGoalSnapshot, origin _: CodexGoalMutationOrigin,
        authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        throw CodexThreadTransferError.unavailable
    }

    func pauseActiveThreadGoal(
        threadID _: String, expectedGoal _: CodexThreadGoalSnapshot,
        authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        throw CodexThreadTransferError.unavailable
    }

    func pauseThreadForWorkReserve(threadID _: String) async throws {
        throw CodexThreadTransferError.unavailable
    }

    @discardableResult
    func pauseThreadForWorkReserve(
        threadID: String, authorize: @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try await authorize()
        try await pauseThreadForWorkReserve(threadID: threadID)
        return false
    }

    func hasExactUserTurn(threadID _: String, text _: String) async throws -> Bool {
        false
    }

    func readInjectedHandoffText(threadID _: String) async throws -> String? {
        nil
    }

    func sessionsForMaterialization(limit _: Int) async throws -> [CodexSessionRecord] {
        []
    }

    func instructionSources(threadID _: String, workingDirectory _: URL) async throws -> [String] {
        throw CodexInstructionSourceError.runtimeUnavailable
    }

    func unarchiveSession(threadID _: String) async throws {
        throw CodexSessionLifecycleCapabilityError.unarchiveUnavailable
    }

    func exportThreadTransfer(threadID _: String) async throws -> CodexThreadTransferPackage {
        throw CodexThreadTransferError.unavailable
    }

    func importThreadTransfer(_: CodexThreadTransferPackage) async throws {
        throw CodexThreadTransferError.unavailable
    }

    func setThreadGoalStatus(threadID _: String, status _: CodexThreadGoalState) async throws {
        throw CodexThreadTransferError.unavailable
    }

    func readThreadGoal(threadID _: String) async throws -> CodexThreadGoalSnapshot? {
        throw CodexThreadTransferError.unavailable
    }

    /// A guarded caller requires an adapter that renews authorization at the mutation boundary.
    func resumePausedThreadGoal(
        threadID _: String, origin _: CodexGoalMutationOrigin,
        authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        throw CodexThreadTransferError.unavailable
    }

    func resumePausedThreadGoal(
        threadID _: String, origin _: CodexGoalMutationOrigin,
    ) async throws -> Bool {
        throw CodexThreadTransferError.unavailable
    }

    func configureTransferredThread(
        threadID _: String, model _: String, reasoningEffort _: String,
        permissions _: SessionPermissionConfiguration, configuration _: Data,
    ) async throws {
        throw CodexThreadTransferError.unavailable
    }

    func configureTransferredThread(threadID _: String, model _: String, reasoningEffort _: String) async throws {
        throw CodexThreadTransferError.unavailable
    }
}

public enum CodexSessionLifecycleCapabilityError: Error, LocalizedError, Sendable {
    case unarchiveUnavailable

    public var errorDescription: String? {
        String(
            localized: "Diese Codex-Laufzeit kann archivierte Sessions nicht wiederherstellen.",
            bundle: .main,
        )
    }
}

public enum CodexSessionMaterializationError: Error, LocalizedError, Sendable {
    case discoveryUnavailable

    public var errorDescription: String? {
        String(
            localized: "Die neue Codex-Session kann nicht zuverlässig ihrer Thread-ID zugeordnet werden.",
            bundle: .main,
        )
    }
}
