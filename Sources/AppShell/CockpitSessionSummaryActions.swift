import ClaudeCLIAdapter
import CodexAPI
import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    var summaryProviders: [RuntimeProviderEntry] {
        RuntimeProviderCatalog.entries(
            codexAccounts: accountController.accounts.filter(\.status.permitsSessionCreation)
                .map { .init(id: $0.id, name: $0.alias) },
            deepSeekAccountIDs: Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id)),
            // This generator uses the subscription evaluator, not the native API-session path.
            claudeAccounts: ClaudeAccountsController.shared.accounts.filter { !$0.isAPI }
                .map { .init(id: $0.id, name: $0.alias) },
        )
    }

    var summaryTargets: [CompanionSummaryTarget] {
        summaryProviders.flatMap { provider in
            provider.accounts.flatMap { account in
                let models = provider.choices(
                    RuntimeProviderCatalog.models(from: modelCatalogController.state(for: account.id)),
                )
                let configured = account.id == summaryCoordinatorAccount
                    ? orchestration?.state.settings.modelStrategy.selection?.model : nil
                return RuntimeProviderCatalog.withCurrent(models, current: configured, efforts: [])
                    .map { model in
                        CompanionSummaryTarget(
                            provider: provider.id.rawValue, accountID: account.id.rawValue,
                            account: account.name, model: model.id, title: model.title,
                        )
                    }
            }
        }
    }

    func loadSummaryTargets() async {
        for account in summaryProviders.flatMap(\.accounts) {
            await modelCatalogController.load(accountID: account.id)
        }
    }

    func startSummary(
        _ source: WorkspaceSession, target: CompanionSummaryTarget, requestID: UUID = UUID(),
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) throws {
        guard let current = workspaceSessions.first(where: { $0.id == source.id }),
              current.accountID == source.accountID, current.threadID == source.threadID,
              let generator = sessionSummaryGenerator,
              let actual = summaryTargets.first(where: { $0.id == target.id }) else { throw SummaryError.unavailable }
        let accountID = AccountID(rawValue: actual.accountID)
        try CockpitAccountWorkReserve.shared.requireWork(accountID)
        let isClaude = actual.provider == RuntimeProviderID.claude.rawValue
        let configuration = isClaude ? ClaudeAccountsController.shared.configurationDirectory(for: accountID) : nil
        let model = OrchestrationModelSelection(
            model: actual.model, reasoningEffort: nil, provider: isClaude ? .claudeCode : .codex,
        )
        try summaries.start(session: source, target: actual, requestID: requestID) { id in
            try await authorize?()
            let history = try await summaryHistory(source)
            guard !history.messages.isEmpty else { throw SummaryError.noHistory }
            let answer = try await generator.generate(
                requestID: id, accountID: accountID, prompt: history.prompt(), model: model,
                claudeConfiguration: configuration,
                authorize: {
                    try Task.checkCancellation()
                    try await authorize?()
                    try await MainActor.run {
                        try CockpitAccountWorkReserve.shared.requireWork(accountID)
                        guard summaryTargets.contains(where: { $0.id == actual.id }) else {
                            throw SummaryError.unavailable
                        }
                    }
                },
            )
            try await authorize?()
            let text = answer.reply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty, text.count <= 16000 else { throw SummaryError.emptyResponse }
            return (history, text, answer.model ?? actual.model)
        }
    }

    func cancelSummary(
        _ session: WorkspaceSession, requestID: UUID,
        stillWanted: @escaping @MainActor @Sendable () -> Bool = { true },
    ) {
        guard stillWanted(), summaries.cancel(session, requestID: requestID) else { return }
        Task {
            guard stillWanted() else { return }
            await sessionSummaryGenerator?.cancel(requestID: requestID)
        }
    }

    func summaryHistory(_ source: WorkspaceSession) async throws -> SessionSummaryHistory {
        guard let thread = source.threadID else { throw SummaryError.noHistory }
        if source.isClaudeSession {
            guard let conversation = UUID(uuidString: thread) else { throw SummaryError.noHistory }
            let directory = URL(fileURLWithPath: source.path)
            let configuration = ClaudeAccountsController.shared.configurationDirectory(for: source.accountID)
            let history = await Task.detached(priority: .utility) {
                ClaudeTranscript.read(
                    sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                )
            }.value
            guard let history else { throw SummaryError.noHistory }
            return SessionSummaryHistory(
                messages: history.messages.map { .init(role: $0.role == .user ? .user : .assistant, text: $0.text) },
                scope: "jüngste sichtbare Nachrichten aus maximal 1,5 MB des Claude-Transkripts; Werkzeugbelege fehlen",
            )
        }
        guard let sessionCommands else { throw SummaryError.unavailable }
        let context = try await sessionCommands.readSummaryContext(
            accountID: source.accountID, threadID: thread,
            limits: .init(maximumMessages: 24, maximumCharacters: 48000),
        )
        return SessionSummaryHistory(
            messages: context.visibleHistory, omitted: context.omittedMessageCount,
            scope: "sichtbare Nachrichten der jüngsten maximal acht nativen Turns; Werkzeugbelege fehlen",
        )
    }
}
