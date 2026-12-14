import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature

extension ModelSelectionSheet {
    func syncDefaultAccountForSelectedProvider() {
        if provider == .claude {
            let accounts = ClaudeAccountsController.shared.accounts
            if let first = accounts.first(where: { !$0.isAPI }) ?? accounts.first,
               !accounts.contains(where: { $0.id == claudeAccountID }) {
                claudeAccountID = first.id
            }
            return
        }
        if provider == .googleAI {
            let accounts = AntigravityAccountsController.shared.accounts
            if let first = accounts.first, !accounts.contains(where: { $0.id == antigravityAccountID }) {
                antigravityAccountID = first.id
            }
            return
        }
        if let first = providerAccounts.first,
           !providerAccounts.contains(where: { $0.id == selectedAccountID }) {
            selectedAccountID = first.id
        }
    }

    var taskFirstProviders: [SessionProvider] {
        var providers: [SessionProvider] = []
        if request.availableAccounts.contains(where: {
            !request.deepSeekAccountIDs.contains($0.id) && !request.xAIAccountIDs.contains($0.id)
        }) {
            providers.append(.openAI)
        }
        if submitClaude != nil {
            providers.append(.claude)
        }
        if submitAntigravity != nil, !AntigravityAccountsController.shared.accounts.isEmpty {
            providers.append(.googleAI)
        }
        if !request.deepSeekAccountIDs.isEmpty {
            providers.append(.deepSeek)
        }
        return providers
    }

    var taskFirstProviderIdentifier: String {
        switch provider {
        case .openAI, .xAI: "codex"
        case .claude: "claude"
        case .googleAI: "antigravity"
        case .deepSeek: "deepseek"
        }
    }

    var taskFirstAccountID: AccountID? {
        switch provider {
        case .claude: claudeAccountID
        case .googleAI: antigravityAccountID
        default: selectedAccountID
        }
    }

    var taskFirstAccountIsAvailable: Bool {
        switch provider {
        case .claude:
            ClaudeAccountsController.shared.accounts.contains { $0.id == claudeAccountID }
        case .googleAI:
            AntigravityAccountsController.shared.accounts.contains { $0.id == antigravityAccountID }
        default:
            providerAccounts.contains { $0.id == selectedAccountID }
        }
    }

    var taskSubmissionDisabled: Bool {
        taskBusy || taskDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || taskFirstProviders.isEmpty
            || (!automaticProvider && (!taskFirstProviders.contains(provider) || !taskFirstAccountIsAvailable))
            || (taskUncertain && !automaticProvider && !automaticSelection)
            || (voice?.target == .newSessionDraft(request.id) && voice?.isCapturing == true)
            || taskFirstManualDisabled
    }

    private var taskFirstManualDisabled: Bool {
        guard !automaticProvider, !automaticSelection else { return false }
        if provider == .claude || provider == .googleAI {
            return !workingDirectoryIsValid || !permissions.canApply(explicitlyAcknowledged: acknowledgesFullAccess)
        }
        return isSubmissionDisabled
    }

    func sendTask() async {
        guard !taskSubmissionDisabled else { return }
        taskBusy = true
        taskError = nil
        defer { taskBusy = false }
        let effectiveMode: NativeAgentMode = agentMode == .standard && planStart == .plan ? .plan : agentMode
        let effectivePlan: SessionPlanStart = effectiveMode == .plan ? .plan : planStart
        CockpitSessionAgentModes.shared.stageDraftMode(
            requestID: taskSubmissionID, mode: effectiveMode, skipInterview: skipInterview,
        )
        do {
            if automaticProvider {
                _ = try await submitTask?(taskDraft, nil, nil, taskSubmissionID, effectivePlan)
            } else if automaticSelection {
                guard let accountID = taskFirstAccountID else { return }
                _ = try await submitTask?(
                    taskDraft, taskFirstProviderIdentifier, accountID, taskSubmissionID, effectivePlan,
                )
            } else {
                guard let directory = await resolvedWorkingDirectory(),
                      let choice = taskFirstManualChoice(
                          directory: directory, mode: effectiveMode, plan: effectivePlan,
                      ) else { return }
                _ = try await submitManualTask?(taskDraft, taskSubmissionID, choice, effectivePlan)
            }
            dismiss()
        } catch {
            _ = CockpitSessionAgentModes.shared.takeDraftMode(requestID: taskSubmissionID)
            taskError = error.localizedDescription
            let canAmend = (error as? NewSessionTaskSubmissionFailure)?.canAmend == true
            taskUncertain = !canAmend
        }
    }

    private func taskFirstManualChoice(
        directory: String, mode: NativeAgentMode, plan: SessionPlanStart,
    ) -> NewSessionManualChoice? {
        switch provider {
        case .claude:
            .claude(.init(
                accountID: claudeAccountID, model: claudeModel, effort: claudeEffort,
                permissions: permissions, workingDirectory: directory,
                startsInPlan: plan == .plan || mode == .plan, agentMode: mode,
            ))
        case .googleAI:
            .antigravity(.init(
                accountID: antigravityAccountID, model: antigravityModel, effort: antigravityEffort,
                permissions: permissions, workingDirectory: directory,
                agentMode: mode, skipInterview: skipInterview,
            ))
        default:
            selection.map { .codex(selectedAccountID, $0, permissions, memory, directory) }
        }
    }
}
