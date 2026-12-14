import CodexAPI
import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature

/// Routes retained native terminals to their existing writer and coordinator evaluations to Codex.
public struct OrchestrationRuntimeRouter: OrchestrationRuntime, OrchestrationTurnResponseReading,
    OrchestrationSubagentTranscriptReading, OrchestrationCoordinatorHistoryBinding {
    let codex: any OrchestrationRuntime
    let claude: ClaudeOrchestrationWorkers
    let cli: CodexCLIOrchestrationWorkers
    let catalogs: (any ModelRuntimeManaging)?

    public init(
        codex: any OrchestrationRuntime, claude: ClaudeOrchestrationWorkers = .shared,
        catalogs: (any ModelRuntimeManaging)? = nil,
        cli: CodexCLIOrchestrationWorkers = .shared,
    ) {
        self.codex = codex
        self.claude = claude
        self.catalogs = catalogs
        self.cli = cli
    }

    public func snapshot(for context: OrchestrationSessionContext) async throws -> OrchestrationRuntimeSnapshot {
        if await claude.manages(context.identity) {
            return try await claude.snapshot(for: context)
        }
        if await cli.manages(context.identity) {
            return try await cli.snapshot(for: context)
        }
        return try await codex.snapshot(for: context)
    }

    public func updatePermissions(
        for context: OrchestrationSessionContext, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> OrchestrationSessionContext {
        guard !context.usesTerminalInput,
              await !(claude.manages(context.identity)), await !(cli.manages(context.identity))
        else { throw OrchestrationError.permissionUpdateUnsupported }
        return try await codex.updatePermissions(for: context, to: permissions, authorize: authorize)
    }

    public func deliver(
        _ decision: OrchestrationDecision, expected: OrchestrationRuntimeSnapshot,
        model: OrchestrationModelSelection?, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        if await claude.manages(decision.target) {
            try await authorize()
            return try await claude.deliver(decision, model: model)
        }
        if await cli.manages(decision.target) {
            return try await cli.deliver(decision, expected: expected, authorize: authorize)
        }
        return try await codex.deliver(decision, expected: expected, model: model, authorize: authorize)
    }

    public func reconcile(
        _ decision: OrchestrationDecision, for context: OrchestrationSessionContext,
    ) async throws -> OrchestrationDeliveryReceipt? {
        if await claude.manages(context.identity) {
            return nil
        }
        if await cli.manages(context.identity) {
            return nil
        }
        return try await codex.reconcile(decision, for: context)
    }

    public func turnResponse(
        for context: OrchestrationSessionContext, turnID: String, marker: String,
    ) async throws -> OrchestrationTurnResponse? {
        if await claude.manages(context.identity) {
            return try await claude.turnResponse(for: context, marker: marker)
        }
        if await cli.manages(context.identity) {
            return try await cli.turnResponse(for: context, marker: marker)
        }
        guard let reader = codex as? any OrchestrationTurnResponseReading else { return nil }
        return try await reader.turnResponse(for: context, turnID: turnID, marker: marker)
    }

    public func subagentTranscript(
        for context: OrchestrationSessionContext, childThreadID: String,
    ) async throws -> OrchestrationSubagentTranscript {
        guard await !(claude.manages(context.identity)),
              await !(cli.manages(context.identity)),
              let reader = codex as? any OrchestrationSubagentTranscriptReading
        else { throw OrchestrationError.notManaged }
        return try await reader.subagentTranscript(for: context, childThreadID: childThreadID)
    }

    public func reactivatePausedGoal(for context: OrchestrationSessionContext) async throws -> Bool {
        try await reactivatePausedGoal(for: context, origin: .automatic, authorize: {})
    }

    public func reactivatePausedGoal(
        for context: OrchestrationSessionContext, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try await reactivatePausedGoal(for: context, origin: .automatic, authorize: authorize)
    }

    public func reactivatePausedGoal(
        for context: OrchestrationSessionContext, origin: CodexGoalMutationOrigin,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        guard await !CockpitManualGoalPauses.holds(context) else { return false }
        if await claude.manages(context.identity) {
            return false
        }
        if await cli.manages(context.identity) {
            return false
        }
        return try await codex.reactivatePausedGoal(for: context, origin: origin) {
            guard await !CockpitManualGoalPauses.holds(context) else {
                throw OrchestrationError.permissionChanged
            }
            try await authorize()
        }
    }

    public func pauseGoalForQuota(
        for context: OrchestrationSessionContext, expectedGoalCreatedAt: Int64,
        authorize: @Sendable () async throws -> Void,
    ) async throws -> Bool {
        if await claude.manages(context.identity) {
            return false
        }
        if await cli.manages(context.identity) {
            return false
        }
        return try await codex.pauseGoalForQuota(
            for: context, expectedGoalCreatedAt: expectedGoalCreatedAt, authorize: authorize,
        )
    }

    /// Every provider's catalog comes from the app's model catalogs; the coordinator's own
    /// connection remains the fallback for app-server accounts.
    public func models(accountID: AccountID) async throws -> [CodexModelOption] {
        if let catalogs, case let .available(snapshot) = await catalogs.modelCatalog(
            accountID: accountID, forceRefresh: false,
        ), !snapshot.visibleModels.isEmpty {
            return snapshot.visibleModels
        }
        return try await codex.models(accountID: accountID)
    }

    /// The Claude coordinator runs on its chosen account; that account's catalog, read like a tile's.
    public func claudeCoordinatorModelIDs() async -> [String] {
        guard let catalogs, let account = await MainActor.run(body: { ClaudeCoordinatorAccount.account?.id }),
              case let .available(snapshot) = await catalogs.modelCatalog(accountID: account, forceRefresh: false)
        else { return [] }
        return snapshot.visibleModels.map(\.model)
    }

    public func bindCoordinatorHistory(accountID: AccountID, historyAccountID: AccountID) async throws {
        guard let binding = codex as? any OrchestrationCoordinatorHistoryBinding else {
            guard accountID == historyAccountID else { throw OrchestrationError.unavailable }
            return
        }
        try await binding.bindCoordinatorHistory(accountID: accountID, historyAccountID: historyAccountID)
    }

    public func bindCoordinatorHistory(
        accountID: AccountID, historyAccountID: AccountID, authorize: @Sendable () async throws -> Void,
    ) async throws {
        guard let binding = codex as? any OrchestrationCoordinatorHistoryBinding else {
            throw OrchestrationError.unavailable
        }
        try await binding.bindCoordinatorHistory(
            accountID: accountID, historyAccountID: historyAccountID, authorize: authorize,
        )
    }

    public func evaluate(
        accountID: AccountID, threadID: String?, prompt: String, model: OrchestrationModelSelection?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment {
        try await codex.evaluate(
            accountID: accountID, threadID: threadID, prompt: prompt, model: model, authorize: authorize,
        )
    }

    public func evaluate(
        accountID: AccountID, threadID: String?, prompt: String, model: OrchestrationModelSelection?,
        reads: OrchestrationCoordinatorReads, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment {
        try await codex.evaluate(
            accountID: accountID, threadID: threadID, prompt: prompt, model: model, reads: reads, authorize: authorize,
        )
    }

    public func evaluate(
        accountID: AccountID, threadID: String?, prompt: String, model: OrchestrationModelSelection?,
        reads: OrchestrationCoordinatorReads, authorize: @escaping @Sendable () async throws -> Void,
        willDispatch: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment {
        try await codex.evaluate(
            accountID: accountID, threadID: threadID, prompt: prompt, model: model,
            reads: reads, authorize: authorize, willDispatch: willDispatch,
        )
    }

    public func events() async -> AsyncStream<OrchestrationRuntimeEvent> {
        let (merged, continuation) = AsyncStream<OrchestrationRuntimeEvent>.makeStream()
        let sources = await [codex.events(), claude.events(), cli.events()]
        let tasks = sources.map { source in
            Task {
                for await event in source {
                    continuation.yield(event)
                }
            }
        }
        continuation.onTermination = { _ in tasks.forEach { $0.cancel() } }
        return merged
    }
}

public extension OrchestrationRuntimeRouter {
    func cancelEvaluation() async {
        await codex.cancelEvaluation()
    }

    func startFreshCoordinatorThread(accountID: AccountID) async {
        await codex.startFreshCoordinatorThread(accountID: accountID)
    }

    func startFreshCoordinatorThread(
        accountID: AccountID, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        try await codex.startFreshCoordinatorThread(accountID: accountID, authorize: authorize)
    }

    func currentCoordinatorThreadID(accountID: AccountID) async -> String? {
        await codex.currentCoordinatorThreadID(accountID: accountID)
    }

    func updateCoordinatorPermissions(
        accountID: AccountID, threadID: String, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        try await codex.updateCoordinatorPermissions(
            accountID: accountID, threadID: threadID, to: permissions, authorize: authorize,
        )
    }

    func configureCoordinatorPermissions(
        accountID: AccountID, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        try await codex.configureCoordinatorPermissions(accountID: accountID, to: permissions, authorize: authorize)
    }

    func updateCoordinatorFastMode(
        accountID: AccountID, threadID: String, enabled: Bool,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        try await codex.updateCoordinatorFastMode(
            accountID: accountID, threadID: threadID, enabled: enabled, authorize: authorize,
        )
    }
}
