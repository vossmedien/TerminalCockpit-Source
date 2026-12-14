import ClaudeCLIAdapter
import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature

extension CockpitRootView {
    func requireRuntimeSwitchBinding(_ transaction: RuntimeSwitchTransaction, source: WorkspaceSession) throws {
        guard let current = windowRegistry.hotSession(for: source.id),
              current.projectID == source.projectID, current.computerUsePolicy == source.computerUsePolicy,
              [transaction.intent.source, transaction.target].compactMap(\.self).contains(where: {
                  let candidateProvider = $0 == transaction.target
                      ? transaction.intent.target.provider
                      : transaction.intent.sourceTarget.provider
                  return RuntimeSwitchSourceBinding(
                      runtimeSwitchSession($0, template: source, provider: candidateProvider),
                  ) == RuntimeSwitchSourceBinding(current)
              }) else { throw RuntimeJournalError.bindingChanged }
        // Prepare and quiesce proved no open start before the checkpoint; from there on an open start of
        // this tile is the switch's own launch, which acceptance awaits and rollback stops as its writer.
        if transaction.target != nil, CockpitResourceComposition.shared.isStartUnknown(source.id) {
            return
        }
        // While this very switch runs, its check runs as that switch: a native port may call it from a
        // task it began on a dispatch queue, which inherits no `executing`. #162 (E2E 2012): every switch
        // of a Claude tile onto Codex took its own hold for a foreign one (SWITCH_HELD), rolled back and
        // restarted the tile. A late check of an ended switch meets the hold again.
        let ownSwitch = CockpitRuntimeSwitchTransactions.liveRequests[source.id] == transaction.intent.requestID
        let executing = ownSwitch ? source.id : CockpitRuntimeSwitchTransactions.executing
        try CockpitRuntimeSwitchTransactions.$executing.withValue(executing) {
            try Self.requireAwakeForRuntimeSwitch(source.id)
        }
    }

    func runtimeSwitchSession(
        _ reference: PersistedSessionReference,
        template: WorkspaceSession,
        provider: RuntimeProviderID? = nil,
    ) -> WorkspaceSession {
        let alias = ClaudeAccountsController.shared.account(reference.accountID)?.alias
            ?? AntigravityAccountsController.shared.account(reference.accountID)?.alias
            ?? accountController.accounts.first(where: { $0.id == reference.accountID })?.alias
            ?? (OpenCodeSessionSupport.isOpenCodeAccount(reference.accountID)
                ? OpenCodeSessionSupport.alias(of: reference.accountID) : template.account)
        let deepSeek = Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id))
        let resolvedProvider = provider ?? RuntimeProviderCatalog.provider(
            of: reference.accountID,
            deepSeekAccountIDs: deepSeek,
        )
        return WorkspaceSession(
            id: reference.id, threadID: reference.threadID, projectID: reference.projectID,
            accountID: reference.accountID, historyAccountID: reference.historyAccountID,
            project: template.project, session: reference.name, account: alias,
            model: reference.model ?? "Standardmodell", reasoning: reference.reasoning ?? "Standard",
            permissions: reference.permissions, memory: reference.memory,
            computerUsePolicy: reference.computerUsePolicy, path: reference.workingDirectory ?? template.path,
            activity: .ready, instructions: template.instructions, transcript: [],
            updatedAt: reference.updatedAt, lastActivityAt: reference.lastActivityAt,
            restoration: .pending, handoffOrigin: reference.handoffOrigin, provider: resolvedProvider,
        )
    }

    func validateRuntimeSwitchTarget(
        _ transaction: RuntimeSwitchTransaction, authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        let target = transaction.intent.target
        try authorize()
        try CockpitAccountWorkReserve.shared.requireWork(target.accountID)
        try requireRuntimeSwitchTargetQuota(target)
        if target.provider == .claude {
            try await validateRuntimeSwitchClaudeLogin(target.accountID)
        } else if target.provider == .antigravity {
            guard AntigravityAccountsController.shared.account(target.accountID) != nil else {
                throw SessionCommandError.accountUnavailable
            }
        } else if target.provider != .openCode {
            try await validateClaudeMigrationTarget(target.accountID, selection: .init(
                model: target.model,
                reasoningEffort: target.reasoningEffort ?? transaction.intent.source.reasoning ?? "medium",
            ))
        }
        await modelCatalogController.load(accountID: target.accountID, forceRefresh: true)
        let models = await loadRuntimeModels(target.accountID)
        try authorize()
        guard models.contains(where: {
            $0.id == target.model && (target.reasoningEffort.map($0.efforts.contains) ?? true)
        })
        else {
            throw NativeControlError(
                "Zielmodell/Denkstufe ist für dieses Konto nicht bestätigt; Quelle bleibt verfügbar.",
            )
        }
        let deepSeek = Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id))
        guard RuntimeProviderCatalog.provider(of: target.accountID, deepSeekAccountIDs: deepSeek) == target.provider
        else {
            throw NativeControlError("Zielanbieter und isoliertes Konto stimmen nicht überein.")
        }
    }

    private func validateRuntimeSwitchClaudeLogin(_ accountID: AccountID) async throws {
        let accounts = ClaudeAccountsController.shared
        guard let account = accounts.account(accountID) else { throw SessionCommandError.accountUnavailable }
        if account.isAPI {
            try await accounts.requireAPIKey(account.id)
        } else {
            // A fresh read through the shared login state names why the target is refused (TC#98).
            let status = await ClaudeAuth.status(
                configurationDirectory: accounts.configurationDirectory(for: account.id),
                environment: ClaudeSessionSupport.loginEnvironment(),
            )
            accounts.record(status, for: account.id)
            let state = ClaudeLoginState(status, now: Date())
            if let reason = ClaudeAccountsController.unusableReason(state) {
                throw NativeControlError("Zielkonto \(account.alias): \(reason); Quelle bleibt verfügbar.")
            }
        }
    }
}
