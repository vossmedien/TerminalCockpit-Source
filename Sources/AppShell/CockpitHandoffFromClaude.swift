import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    /// The same switch dialog for Claude tiles: Codex accounts (the tile's former thread first)
    /// and the other Claude accounts.
    func requestSwitchFromClaude(_ session: WorkspaceSession) {
        let origin = CockpitProviderOrigins.origin(for: session.id)
        pendingSessionHandoff = PendingSessionHandoff(
            current: session, reference: nil,
            targetAccounts: accountController.accounts.filter(\.status.permitsSessionCreation)
                .map { .init(id: $0.id, name: $0.alias) },
            sourceIsActive: false,
            claudeAccounts: ClaudeAccountsController.shared.accounts.map { .init(id: $0.id, name: $0.alias) },
            originAccountID: origin?.accountID,
            deepSeekAccountIDs: Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id)),
        )
    }

    /// Without an explicit model the tile returns to its former thread's model, if it had one.
    func switchTileToCodex(
        _ source: WorkspaceSession, accountID: AccountID, context _: CodexHandoffContext = .init(
            visibleHistory: [],
            goal: nil,
            lastPlan: nil,
        ),
        selection explicit: SessionModelSelection? = nil, preview _: RuntimeSwitchPreview? = nil,
        authorize: @escaping @MainActor @Sendable () throws -> Void = {},
    ) async throws {
        let origin = CockpitProviderOrigins.origin(for: source.id).flatMap { $0.accountID == accountID ? $0 : nil }
        let selection = explicit ?? SessionModelSelection(
            model: origin?.model ?? "gpt-6-astra", reasoningEffort: origin?.reasoning ?? "xhigh",
        )
        let deepSeek = Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id))
        try await delegateRuntimeSwitch(source, to: .init(
            provider: RuntimeProviderCatalog.provider(of: accountID, deepSeekAccountIDs: deepSeek),
            accountID: accountID, model: selection.model, reasoningEffort: selection.reasoningEffort,
        ), policy: .interruptActiveTurn, authorize: authorize)
    }

    func switchClaudeAccount(
        _ source: WorkspaceSession, to target: SessionRuntimeTarget, effort _: String,
        context _: CodexHandoffContext?, authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        try await delegateRuntimeSwitch(source, to: target, policy: .interruptActiveTurn, authorize: authorize)
    }

    func claudeHandoffContext(for session: WorkspaceSession) async -> CodexHandoffContext {
        guard let conversation = session.threadID.flatMap(UUID.init(uuidString:)) else {
            return .init(visibleHistory: [], goal: nil, lastPlan: nil)
        }
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        let messages = await Task.detached(priority: .userInitiated) {
            ClaudeTranscript.read(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                tailBytes: Int.max,
            )?.messages ?? []
        }.value
        let recent = messages.suffix(16).map { message in
            CodexVisibleMessage(
                role: message.role == .user ? .user : .assistant,
                text: String(message.text.prefix(2000)),
            )
        }
        return .init(
            visibleHistory: Array(recent), goal: nil,
            lastPlan: WorkerChecklistText.openSteps(SessionChecklistMonitor.shared.lists[session.id]),
            omittedMessageCount: max(0, messages.count - recent.count),
            coverage: .init(truncatedMessageCount: messages.suffix(16).filter { $0.text.count > 2000 }.count),
        )
    }
}
