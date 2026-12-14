import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    /// A provider change takes the same provider-neutral coordinator path as `runtime-switch`.
    func applyBulkCoordinatorProviderSwitch(
        current: SessionRuntimeTarget, target: SessionRuntimeTarget, permit: CockpitGlobalStopPermit,
    ) async -> BulkRuntimeControlReceipt {
        do {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        } catch {
            return .init(subject: .coordinator, outcome: .cancelled, source: current, target: target)
        }
        let (line, changed) = await switchCoordinator(.init(
            session: RuntimeSwitchRequest.coordinator, provider: target.provider.rawValue,
            account: target.accountID.rawValue.uuidString, model: target.model, reasoning: target.reasoningEffort,
            origin: .app,
        ))
        return .init(
            subject: .coordinator, outcome: changed ? .applied : .unconfirmed(line),
            source: current, target: target, observed: changed ? target : nil,
        )
    }

    func bulkCoordinatorTarget() throws -> SessionRuntimeTarget {
        if let selection = orchestration?.state.settings.modelStrategy.selection,
           selection.effectiveProvider == .claudeCode {
            guard let account = ClaudeCoordinatorAccount.account?.id else {
                throw NativeControlError(OrchestrationError.claudeAccountMissing.localizedDescription)
            }
            return .init(
                provider: .claude, accountID: account,
                model: selection.model, reasoningEffort: selection.reasoningEffort,
            )
        }
        if let settings = orchestration?.state.settings,
           let selection = settings.modelStrategy.selection, selection.effectiveProvider == .openCode,
           let account = settings.orchestratorAccountID {
            return .init(
                provider: .openCode, accountID: account,
                model: selection.model, reasoningEffort: selection.reasoningEffort,
            )
        }
        guard let settings = orchestration?.state.settings, let account = settings.orchestratorAccountID,
              let selection = settings.modelStrategy.selection, selection.effectiveProvider == .codex else {
            throw NativeControlError("Keine bestätigte Koordinatorbindung; Sammelwechsel nicht ausgeführt.")
        }
        let deepSeek = Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id))
        return .init(
            provider: RuntimeProviderCatalog.provider(of: account, deepSeekAccountIDs: deepSeek),
            accountID: account,
            model: selection.model,
            reasoningEffort: selection.reasoningEffort,
        )
    }

    func applyBulkCoordinator(
        _ changes: BulkRuntimeControlRequest, permit: CockpitGlobalStopPermit,
    ) async throws -> BulkRuntimeControlReceipt {
        let policy = CockpitGlobalStopPolicy.shared
        try policy.requireWorkAllowed(permit)
        let settings = orchestration?.state.settings
        let current = try bulkCoordinatorTarget()
        let target = try changes.target(from: current, resolver: runtimeControlResolver)
        if target.provider != current.provider || current.provider == .claude {
            return await applyBulkCoordinatorProviderSwitch(current: current, target: target, permit: permit)
        }
        let permissions = changes.permissions(from: settings?.coordinatorPermissions ?? .restrictiveFallback)
        guard RuntimeSwitchKind(from: current, to: target) != .none || changes.changesPermissions else {
            return .init(subject: .coordinator, outcome: .unchanged, source: current, target: target, observed: current)
        }
        // controlCoordinator drains the current reply before reading its original binding and
        // performs the same fresh account-model validation under that transfer fence.
        do {
            _ = try await controlCoordinator(.init(
                kind: .switchAccount, account: target.accountID.rawValue.uuidString,
                model: target.model, reasoning: target.reasoningEffort,
                sandboxMode: changes.sandboxMode?.rawValue, approvalPolicy: changes.approvalPolicy?.rawValue,
            ), isManualConfiguration: true)
        } catch {
            return .init(
                subject: .coordinator,
                outcome: .unconfirmed(error.localizedDescription),
                source: current,
                target: target,
            )
        }
        return coordinatorBulkReceipt(current: current, target: target, permissions: permissions)
    }

    private func coordinatorBulkReceipt(
        current: SessionRuntimeTarget, target: SessionRuntimeTarget, permissions: SessionPermissionConfiguration,
    ) -> BulkRuntimeControlReceipt {
        let after = orchestration?.state.settings
        let confirmed = after?.orchestratorAccountID == target.accountID
            && after?.modelStrategy.selection?.model == target.model
            && after?.modelStrategy.selection?.reasoningEffort == target.reasoningEffort
            && (after?.coordinatorPermissions ?? .restrictiveFallback) == permissions
        return .init(
            subject: .coordinator, outcome: confirmed ? .applied : .unconfirmed("Koordinatorziel nicht bestätigt."),
            source: current, target: target, observed: confirmed ? target : nil,
        )
    }
}
