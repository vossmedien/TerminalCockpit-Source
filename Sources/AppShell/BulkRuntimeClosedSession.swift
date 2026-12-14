import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

/// A session that still belongs to the workspace but has no visible tile and no running process has
/// nothing to interrupt: a runtime switch only saves a new binding for it. Everything a switch needs
/// to prove at a running process is checked by the caller; this type owns the new binding only.
enum BulkClosedSessionRetarget {
    /// Only an unchanged provider and account keep the native thread valid. Moving the tile to
    /// another account of the same provider may start fresh as well; the Codex account transfer with
    /// its history check is a separate, established path and never passes through here. A closed
    /// Claude lead is the exception: its conversation is its transcript, which its next start brings
    /// along (ADR 0055 point 1), and a lead that lost it would answer no report it waited for.
    static func keepsThread(
        current: SessionRuntimeTarget, target: SessionRuntimeTarget, claudeLead: Bool = false,
    ) -> Bool {
        current.provider == target.provider
            && (current.accountID == target.accountID || (claudeLead && target.provider == .claude))
    }

    /// The saved binding of a closed tile. A dropped thread also drops its history account: the next
    /// start opens a fresh native session on `target`. The transcript stays readable until then.
    static func configured(
        _ session: WorkspaceSession, target: SessionRuntimeTarget, accountName: String,
        permissions: SessionPermissionConfiguration, keepsThread: Bool,
    ) -> WorkspaceSession {
        let moved = keepsThread && target.accountID != session.accountID
        return WorkspaceSession(
            id: session.id,
            threadID: keepsThread ? session.threadID : nil,
            projectID: session.projectID,
            accountID: target.accountID,
            historyAccountID: moved ? session.effectiveHistoryAccountID : keepsThread ? session.historyAccountID : nil,
            project: session.project,
            session: session.session,
            account: accountName,
            model: target.model,
            reasoning: target.reasoningEffort ?? session.reasoning,
            permissions: permissions,
            memory: session.memory,
            computerUsePolicy: session.computerUsePolicy,
            path: session.path,
            activity: session.activity,
            instructions: session.instructions,
            transcript: session.transcript,
            updatedAt: Date(),
            // A start that failed on the old account says nothing about the new one.
            restoration: moved ? .pending : session.restoration,
            handoffOrigin: session.handoffOrigin,
            provider: target.provider,
        )
    }
}

/// Which tiles of a batch get the live switch with its handover turn, and which only take the new
/// binding for their next start. Facts are gathered by `stoppedTileTakesBindingOnly`.
enum BulkRuntimeHandoffScope {
    /// The tile's native goal as its own record shows it.
    enum Goal: Equatable {
        case none, complete, cleared, unfinished
        /// The native thread is not loaded; nothing can be read without a start.
        case unloaded
        /// Any other read failure: no evidence either way.
        case unreadable

        init(state: String?) {
            switch state {
            case nil: self = .none
            case "complete": self = .complete
            case "cleared": self = .cleared
            default: self = .unfinished
            }
        }
    }

    struct Facts: Equatable {
        var running = false
        var changesPermissions = false
        var kind = RuntimeSwitchKind.account
        /// A bound project lead: its binding names a conversation.
        var boundLead = false
        /// The bound lead's conversation survives a binding-only switch (a Claude lead on Claude).
        var leadKeepsThread = false
        var inputWaiting = false
        var openDelegation = false
        /// An open goal the Cockpit remembers apart from the native record (task, restart, user pause).
        var goalRemembered = false
        /// An orchestration task or an unfinished work package names the tile, as for the cold archive.
        var openTask = false
        /// Open checklist steps the live handover would carry (`RuntimeHandoffPackage.work.plan`).
        var openChecklist = false
        /// Uncommitted changes in the tile's folder, or a status that could not be read.
        var worktreeChanged = false
        /// The tile sleeps: a sleeping lead stays reachable for its watchdog only while asleep.
        var sleeping = false
        var goal = Goal.none
    }

    /// A stopped tile without open work only takes the new binding (TC#152). Open work is a running
    /// process, a goal (native or remembered), a task or package, a delegation, a waiting input, open
    /// checklist steps or uncommitted changes; an unreadable goal or status counts as open. A model-only
    /// change keeps its own inactive path; a lead whose conversation would not survive, and a sleeping
    /// lead its watchdog must still wake, keep the live switch.
    static func takesBindingOnly(_ facts: Facts) -> Bool {
        guard !facts.running, !facts.changesPermissions, facts.kind == .account || facts.kind == .provider,
              !facts.boundLead || (facts.leadKeepsThread && !facts.sleeping),
              !facts.inputWaiting, !facts.openDelegation, !facts.goalRemembered, !facts.openTask,
              !facts.openChecklist, !facts.worktreeChanged else { return false }
        return [.none, .complete, .cleared, .unloaded].contains(facts.goal)
    }
}

extension CockpitRootView {
    /// A tile without a visible tile and without a running process is not started here: the switch
    /// saves the binding it would otherwise have started. A provider or account change cannot keep
    /// the native thread, so that tile begins a fresh session at its next start.
    func configureClosedBulkSession(
        _ source: WorkspaceSession, current: SessionRuntimeTarget, target: SessionRuntimeTarget,
        permissions: SessionPermissionConfiguration, permit: CockpitGlobalStopPermit,
        transition: CockpitAccountSwitchTransition?, bindingOnly: Bool = false,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws -> Bool {
        // A visible tile stays with the live switch, which starts its target, unless that switch has
        // nothing to carry over (`stoppedTileTakesBindingOnly`); a running one always does.
        guard bindingOnly || !bulkRuntimeSessions.contains(where: { $0.id == source.id }),
              runtimeStore.runtime(for: source.id)?.lifecycle.isRunning != true else { return false }
        let policy = CockpitGlobalStopPolicy.shared
        // A sleep record or an unresolved start still names the old binding: it stays protected.
        try await requireRuntimeSwitchSourceReady(source)
        guard allowsStoppedAccountInspection(source) else {
            throw SessionAccountTransferError(.processInspection, "Originalruntime nicht bestätigt gestoppt.")
        }
        let models = await loadRuntimeModels(target.accountID)
        try authorize()
        try policy.requireWorkAllowed(permit)
        try requireBulkModel(target, models: models)
        guard let accountName = runtimeAccountName(for: target) else {
            throw SessionAccountTransferError(
                .targetValidation, SessionCommandError.accountUnavailable.localizedDescription,
            )
        }
        try CockpitNativeThreadMutation.begin(source.id)
        defer { CockpitNativeThreadMutation.end(source.id) }
        guard let fresh = windowRegistry.hotSession(for: source.id),
              RuntimeSwitchSourceBinding(fresh) == RuntimeSwitchSourceBinding(source) else {
            throw SessionAccountTransferError(
                .sourceValidation, "Die Sessionbindung wurde inzwischen geändert oder geschlossen.",
            )
        }
        let lead = isRebindableClaudeLead(source)
        let keepsThread = BulkClosedSessionRetarget.keepsThread(current: current, target: target, claudeLead: lead)
        try requireAccountTransferLeadInputClear(source, allowsCarry: keepsThread)
        let configured = BulkClosedSessionRetarget.configured(
            fresh, target: target, accountName: accountName, permissions: permissions, keepsThread: keepsThread,
        )
        try transition?.recordTarget(configured, replacing: fresh)
        try await persistStoppedAccount(configured, replacing: fresh) {
            try authorize()
            try policy.requireWorkAllowed(permit)
        }
        // Its transcript and waiting inputs follow; whatever starts it next resumes that conversation.
        if lead, keepsThread, target.accountID != fresh.accountID {
            _ = await claudeLeadConversationGone(configured)
            try await rebindAccountTransferredProjectLead(from: fresh, to: configured)
        }
        return true
    }

    /// The rebind refuses any other tile, so its inputs could not follow.
    func isRebindableClaudeLead(_ source: WorkspaceSession) -> Bool {
        source.isClaudeSession && accountTransferLeadBinding(source) != nil
            && Self.isExplicitProjectLeadRole(CockpitSessionRoles.shared.roles[source.id]?.name ?? "")
    }

    /// The display name of a switch target's account; `nil` when no login or OpenCode profile owns it.
    func runtimeAccountName(for target: SessionRuntimeTarget) -> String? {
        if let account = accountController.accounts.first(where: { $0.id == target.accountID }) {
            return account.alias
        }
        if let claude = ClaudeAccountsController.shared.account(target.accountID) {
            return claude.alias
        }
        return OpenCodeSessionSupport.isOpenCodeAccount(target.accountID) ? OpenCodeSessionSupport
            .alias(of: target.accountID) : nil
    }
}
