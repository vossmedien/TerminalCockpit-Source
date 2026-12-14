import CodexAPI
import CoreDomain
import Foundation
import InstructionFeature
import MemoryFeature
import PersistenceAPI

public actor SessionCommandCoordinator {
    private var commanders: [AccountID: any CodexSessionCommanding]
    var historyBindings: [CodexThreadKey: AccountID] = [:]
    var historyCommanderProvider: (@Sendable (AccountID, AccountID) async throws -> any CodexSessionCommanding)?
    var nativeWorkProvider: (@Sendable (AccountID, AccountID, String, SessionID?) async throws -> NativeWorkReadLease?)?
    var nativeWorkProviderRevision: UInt64 = 0
    let launchPlanner: any CodexLaunchPlanning
    let memoryConfigurator: MemoryLaunchConfigurator
    let instructionBuilder: InstructionSnapshotBuilder
    /// A new Codex thread's developer instructions: the user's standing instruction, the task-list
    /// sentence and the question rule, read at every launch.
    let standingInstruction: @Sendable () -> String
    var workRestrictedAccounts = Set<AccountID>()

    public init(
        commanders: [any CodexSessionCommanding],
        launchPlanner: any CodexLaunchPlanning,
        memoryConfigurator: MemoryLaunchConfigurator = MemoryLaunchConfigurator(serverExecutableURL: nil),
        instructionBuilder: InstructionSnapshotBuilder = InstructionSnapshotBuilder(),
        standingInstruction: @escaping @Sendable () -> String = {
            SessionUserQuestions.codexInstructions(
                SessionTaskList.codexInstructions(standing: SessionStandingInstruction.current),
            )
        },
    ) {
        self.commanders = Dictionary(
            commanders.map { ($0.account.id, $0) },
            uniquingKeysWith: { current, _ in current },
        )
        self.launchPlanner = launchPlanner
        self.memoryConfigurator = memoryConfigurator
        self.instructionBuilder = instructionBuilder
        self.standingInstruction = standingInstruction
    }

    public var accounts: [CodexAccountDescriptor] {
        commanders.values.map(\.account).sorted { $0.name < $1.name }
    }

    public func replaceCommanders(_ commanders: [any CodexSessionCommanding]) {
        self.commanders = Dictionary(
            commanders.map { ($0.account.id, $0) },
            uniquingKeysWith: { current, _ in current },
        )
    }

    public func open(
        _ reference: ProjectSessionReference,
        permissions: SessionPermissionConfiguration? = nil,
        retainedInstructions: InstructionSnapshot? = nil,
    ) async throws -> CodexSessionLaunch {
        let commander = try await threadCommander(accountID: reference.account.id, threadID: reference.threadID)
        return try await launch(
            threadID: reference.threadID,
            title: reference.title,
            model: reference.model,
            reasoningEffort: reference.reasoning,
            permissions: permissions ?? reference.permissions,
            memory: reference.memory,
            workingDirectory: URL(fileURLWithPath: referenceWorkingDirectory(reference), isDirectory: true),
            commander: commander,
            retainedInstructions: retainedInstructions,
            lastActivityAt: reference.updatedAt,
        )
    }

    public func restore(
        _ reference: PersistedSessionReference,
        workingDirectory: URL,
        permissions: SessionPermissionConfiguration? = nil,
    ) async throws -> CodexSessionLaunch {
        guard let threadID = reference.threadID else { throw SessionCommandError.missingThreadID }
        historyBindings[.init(accountID: reference.accountID, threadID: threadID)] = reference.effectiveHistoryAccountID
        let commander = try await threadCommander(accountID: reference.accountID, threadID: threadID)
        return try await launch(
            threadID: threadID,
            title: reference.name,
            model: reference.model,
            reasoningEffort: reference.reasoning,
            permissions: permissions ?? reference.permissions,
            memory: reference.memory,
            workingDirectory: workingDirectory,
            commander: commander,
            lastActivityAt: reference.updatedAt,
        )
    }

    public func fork(_ reference: ProjectSessionReference) async throws -> CodexSessionLaunch {
        try requireProjectWork(accountID: reference.account.id)
        let commander = try await threadCommander(accountID: reference.account.id, threadID: reference.threadID)
        let workingDirectory = URL(
            fileURLWithPath: referenceWorkingDirectory(reference),
            isDirectory: true,
        )
        let created = try await commander.forkSession(
            threadID: reference.threadID,
            workingDirectory: workingDirectory,
            model: reference.model,
        )
        return try await launch(
            created: created,
            fallbackTitle: "\(reference.title) – Fork",
            reasoningEffort: reference.reasoning,
            permissions: reference.permissions,
            memory: reference.memory,
            commander: commander,
        )
    }

    public func rename(_ reference: ProjectSessionReference, to name: String) async throws {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { throw SessionCommandError.emptyName }
        try await threadCommander(accountID: reference.account.id, threadID: reference.threadID).renameSession(
            threadID: reference.threadID,
            name: normalized,
        )
    }

    public func archive(_ reference: ProjectSessionReference) async throws {
        try await threadCommander(accountID: reference.account.id, threadID: reference.threadID)
            .archiveSession(threadID: reference.threadID)
    }

    public func unarchive(_ reference: ProjectSessionReference) async throws {
        guard reference.archived else { throw SessionCommandError.sessionNotArchived }
        try await threadCommander(accountID: reference.account.id, threadID: reference.threadID)
            .unarchiveSession(threadID: reference.threadID)
    }

    public func interruptActiveTurn(_ reference: ProjectSessionReference) async throws -> Bool {
        try await threadCommander(accountID: reference.account.id, threadID: reference.threadID)
            .interruptActiveTurn(threadID: reference.threadID)
    }

    public func handoff(
        _ source: ProjectSessionReference,
        to targetAccountID: AccountID,
        turnPolicy: SessionHandoffTurnPolicy,
        waitTimeout: Duration = .seconds(300),
        limits: CodexHandoffLimits = CodexHandoffLimits(),
        expectedContext: CodexHandoffContext? = nil,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> SessionHandoffOutcome {
        guard source.account.id != targetAccountID else { throw SessionHandoffError.sameAccount }
        let sourceCommander = try await threadCommander(accountID: source.account.id, threadID: source.threadID)
        let targetCommander = try commander(for: targetAccountID)
        try await settleSourceTurn(
            threadID: source.threadID,
            commander: sourceCommander,
            policy: turnPolicy,
            timeout: waitTimeout, authorize: authorize,
        )
        let context = try await sourceCommander.readHandoffContext(threadID: source.threadID, limits: limits)
        try context.requirePreviewMatch(expectedContext)
        try await authorize?()
        let directory = URL(fileURLWithPath: referenceWorkingDirectory(source), isDirectory: true)
        let created = if let authorize {
            try await targetCommander.startSession(
                workingDirectory: directory, model: source.model, developerInstructions: nativeDeveloperInstructions,
                authorize: authorize,
            )
        } else {
            try await targetCommander.startSession(
                workingDirectory: directory, model: source.model, developerInstructions: nativeDeveloperInstructions,
            )
        }
        return try await completeHandoff(
            source: source,
            context: context,
            created: created,
            targetCommander: targetCommander,
            reasoningEffort: source.reasoning,
            permissions: source.permissions,
            memory: source.memory,
            authorize: authorize,
        )
    }

    public func rollbackHandoff(_ outcome: SessionHandoffOutcome) async throws {
        guard let threadID = outcome.launch.threadID else { throw SessionCommandError.missingThreadID }
        try await commander(for: outcome.launch.account.id).archiveSession(threadID: threadID)
    }

    func commander(for accountID: AccountID) throws -> any CodexSessionCommanding {
        guard let commander = commanders[accountID] else {
            throw SessionCommandError.accountUnavailable
        }
        return commander
    }
}
