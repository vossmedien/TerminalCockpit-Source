import CoreDomain
import Foundation

extension OrchestrationController {
    /// Every confirmed native change refreshes the managed context. Only an explicit user
    /// selection pins the task; automatic switches retain its existing strategy.
    public func recordModelSelection(
        _ context: OrchestrationSessionContext, recordsManualChoice: Bool,
    ) async {
        setContext(context)
        guard let index = state.tasks.firstIndex(where: {
            !$0.isArchived && $0.responsibleSession == context.identity
        }) else { return }
        state.tasks[index].snapshot.model = context.model?.model
        state.tasks[index].snapshot.reasoningEffort = context.model?.reasoningEffort
        if recordsManualChoice {
            await setModelStrategy(.init(kind: .fixed, selection: context.model), taskID: state.tasks[index].id)
        } else {
            do { try await persist() } catch { fail(error) }
        }
    }

    func reconcileConfiguredModel(at index: Int, snapshot: OrchestrationRuntimeSnapshot) {
        let configured = snapshot.configuredModel
        let previous = state.tasks[index].snapshot
        let modelChanged = previous.model != nil && configured != nil
            && (previous.model != configured?.model || previous.reasoningEffort != configured?.reasoningEffort)
        let providerChanged = previous.configuredProvider != nil && snapshot.configuredProvider != nil
            && previous.configuredProvider != snapshot.configuredProvider
        // Claude tiles change model or provider only through the Cockpit (handoff, switch sheet,
        // automatic choice), and the sheet records a user choice itself; nothing was typed in a terminal.
        let claude = OrchestrationRuntimeSnapshot.claudeProvider
        let viaCockpit = [previous.configuredProvider, snapshot.configuredProvider].contains(claude)
        if modelChanged || providerChanged, !viaCockpit,
           state.tasks[index].modelStrategy.kind == .automatic,
           !delivering.contains(snapshot.identity) {
            state.tasks[index].modelStrategy = .init(kind: .fixed, selection: configured)
            state.settings.policy.version += 1
            invalidatePendingDecisions()
            notice = String(
                localized: """
                Die Modell- oder Anbieterwahl wurde in Codex geändert. Diese Sitzung bleibt bei der Nutzervorgabe, \
                bis du automatische Modellwahl erneut aktivierst.
                """,
                bundle: .main,
            )
        }
        state.tasks[index].snapshot.model = configured?.model
        state.tasks[index].snapshot.reasoningEffort = configured?.reasoningEffort
        state.tasks[index].snapshot.configuredProvider = snapshot.configuredProvider
    }

    /// Tasks used to start fixed on the tile's model at selection time, which looked like a user
    /// choice; the user wants every task's model chosen per step. Runs once.
    func adoptAutomaticModelChoice() -> Bool {
        guard state.settings.automaticModelChoiceAdopted != true else { return false }
        for index in state.tasks.indices where !state.tasks[index].isArchived {
            state.tasks[index].modelStrategy.kind = .automatic
        }
        state.settings.automaticModelChoiceAdopted = true
        return true
    }

    /// "model: efforts" per account of the tasks with automatic model choice, for the prompt.
    /// A catalog that cannot be read leaves that task without options: it keeps its model.
    func automaticModelOptions(
        for changed: [OrchestrationTaskID: OrchestrationRuntimeSnapshot], now: Date = Date(),
        includesFixedParents: Bool = false,
    ) async -> [AccountID: [String]] {
        var accounts = Set<AccountID>()
        for (taskID, snapshot) in changed {
            if let task = task(for: taskID), includesFixedParents || task.modelStrategy.kind == .automatic {
                accounts.insert(snapshot.identity.accountID)
            }
        }
        let coordinatorAccountID = state.settings.orchestratorAccountID
        return await quotaCoordinator.automaticModelOptions(for: accounts, now: now) { [weak self] accountID in
            if accountID == coordinatorAccountID {
                try await self?.bindCoordinatorHistory(accountID: accountID)
            }
        }
    }

    func automaticParentModelOptions(
        from allOptions: [AccountID: [String]],
        snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
    ) -> [AccountID: [String]] {
        var automaticAccounts = Set<AccountID>()
        for (taskID, snapshot) in snapshots {
            if let task = task(for: taskID), task.modelStrategy.kind == .automatic {
                automaticAccounts.insert(snapshot.identity.accountID)
            }
        }
        return allOptions.filter { automaticAccounts.contains($0.key) }
    }
}
