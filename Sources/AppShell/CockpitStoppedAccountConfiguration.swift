import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    func restoreHistoryBindings() async -> Bool {
        do {
            try await sessionCommands?.setHistoryBindings(persistenceController.sessionReferences)
            return true
        } catch {
            projectNotice = ProjectNotice(title: "Sessionaktion fehlgeschlagen", message: error.localizedDescription)
            return false
        }
    }

    /// A stopped batch only validates and persists bindings. It cannot release STOP or start work.
    func configureStoppedSessions(
        _ subjects: [BulkRuntimeControlSubject], changes: BulkRuntimeControlRequest,
        report: @escaping @MainActor (BulkRuntimeControlReceipt) -> Void,
    ) async -> [BulkRuntimeControlReceipt] {
        let policy = CockpitGlobalStopPolicy.shared
        guard !CockpitClaudeMigration.isRunning, let permit = try? policy.stoppedConfigurationPermit() else {
            return subjects.map { subject in
                let receipt = BulkRuntimeControlReceipt(subject: subject, outcome: .cancelled)
                report(receipt)
                return receipt
            }
        }
        CockpitClaudeMigration.begin()
        defer { CockpitClaudeMigration.end() }
        return await BulkRuntimeControlExecutor.run(
            subjects: subjects,
            canContinue: { (try? policy.requireStoppedConfiguration(permit)) != nil },
            apply: { subject in
                switch subject {
                case let .session(id):
                    try await configureStoppedSession(id, changes: changes, permit: permit)
                case .coordinator:
                    try await configureStoppedCoordinator(changes, permit: permit)
                }
            }, report: report,
        )
    }

    private func configureStoppedSession(
        _ id: SessionID, changes: BulkRuntimeControlRequest, permit: CockpitStoppedConfigurationPermit,
    ) async throws -> BulkRuntimeControlReceipt {
        let source = try bulkRuntimeSource(id, changes: changes)
        try CockpitNativeThreadMutation.begin(source.id)
        defer { CockpitNativeThreadMutation.end(source.id) }
        let request = runtimeSwitchRequest(for: source)
        let current = request.runtimeTarget
        let target = try changes.target(
            from: current,
            resolver: runtimeControlResolver,
            origin: request.originAccountID,
        )
        let configured = try await configureStoppedAccount(
            source, target: target, permissions: changes.permissions(from: source.permissions),
            authorize: { try CockpitGlobalStopPolicy.shared.requireStoppedConfiguration(permit) },
        )
        await rememberBulkModelChoice(configured, changes: changes) {}
        return .init(subject: .session(id), outcome: .applied, source: current, target: target)
    }

    /// Shared by ordinary account switches and GlobalSTOP: validate/save, never stop or restore.
    func configureStoppedAccount(
        _ source: WorkspaceSession, target: SessionRuntimeTarget, permissions: SessionPermissionConfiguration,
        transition: CockpitAccountSwitchTransition? = nil,
        authorize: @escaping @MainActor () throws -> Void,
    ) async throws -> WorkspaceSession {
        guard let commands = sessionCommands else {
            throw SessionAccountTransferError(.sourceValidation, "Die native Steuerverbindung ist nicht verfügbar.")
        }
        try transition?.requireSource(source, targetAccountID: target.accountID)
        try await requireRuntimeSwitchSourceReady(source)
        let runtime = runtimeStore.runtime(for: source.id), state = runtime?.lifecycle.state
        let check: @MainActor (WorkspaceSession) throws -> Void = { expected in
            try Task.checkCancellation()
            try authorize()
            guard self.runtimeStore.runtime(for: source.id) === runtime,
                  runtime?.lifecycle.state == state else {
                throw SessionAccountTransferError(.sourceValidation, "Originalruntime während der Prüfung geändert.")
            }
            guard let fresh = self.windowRegistry.hotSession(for: source.id),
                  fresh.projectID == expected.projectID,
                  RuntimeSwitchSourceBinding(fresh) == RuntimeSwitchSourceBinding(expected) else {
                throw SessionAccountTransferError(
                    .sourceValidation, "Originale Session-, Thread- oder Historybindung geändert.",
                )
            }
            guard self.allowsStoppedAccountInspection(fresh) else {
                throw SessionAccountTransferError(.processInspection, "Originalruntime nicht bestätigt gestoppt.")
            }
        }
        try check(source)
        try requireAccountTransferLeadInputClear(source)
        let processes = try await requireStoppedAccountProcesses(source) { try check(source) }
        return try await configureStoppedAccountTarget(
            source, target: target, permissions: permissions, transition: transition,
            commands: commands, processes: processes, check: check,
        )
    }

    private func configureStoppedAccountTarget(
        _ source: WorkspaceSession, target: SessionRuntimeTarget, permissions: SessionPermissionConfiguration,
        transition: CockpitAccountSwitchTransition?, commands: SessionCommandCoordinator,
        processes: [OrchestrationProcessBinding], check: @MainActor (WorkspaceSession) throws -> Void,
    ) async throws -> WorkspaceSession {
        let current = runtimeSwitchRequest(for: source).runtimeTarget
        try await validateStoppedTarget(current: current, target: target) { try check(source) }
        if let threadID = source.threadID {
            try await validateStoppedHistoryBinding(
                commands: commands, targetAccountID: target.accountID,
                historyAccountID: source.effectiveHistoryAccountID, threadID: threadID,
            )
        }
        let beforePersistence = try await requireStoppedAccountProcesses(source) { try check(source) }
        guard processes == beforePersistence else {
            throw SessionAccountTransferError(.processInspection, "Originalprozessbindung vor dem Speichern geändert.")
        }
        guard let fresh = windowRegistry.hotSession(for: source.id) else {
            throw SessionAccountTransferError(.sourceValidation, "Die ursprüngliche Session ist nicht mehr vorhanden.")
        }
        guard let targetAccount = accountController.accounts.first(where: { $0.id == target.accountID }) else {
            throw SessionAccountTransferError(
                .targetValidation, SessionCommandError.accountUnavailable.localizedDescription,
            )
        }
        let configured = fresh.movedToAccount(
            target.accountID, name: targetAccount.alias, startsImmediately: false, provider: target.provider,
        )
        .withConfiguredModel(target.model, reasoning: target.reasoningEffort ?? fresh.reasoning)
        .withPermissions(permissions)
        try check(fresh)
        try transition?.recordTarget(configured, replacing: fresh)
        try await persistStoppedAccount(configured, replacing: fresh) {
            let after = try await requireStoppedAccountProcesses(source) { try check(configured) }
            guard processes == after else {
                throw SessionAccountTransferError(.processInspection, "Originalprozessbindung beim Speichern geändert.")
            }
        }
        try await rebindAccountTransferredProjectLead(from: fresh, to: configured)
        CockpitLastSessionSettings.rebindAccount(from: source.accountID, to: target.accountID, for: source.projectID)
        return configured
    }

    private func validateStoppedHistoryBinding(
        commands: SessionCommandCoordinator, targetAccountID: AccountID,
        historyAccountID: AccountID, threadID: String,
    ) async throws {
        do {
            _ = try await commands.validateHistoryBinding(
                accountID: targetAccountID, historyAccountID: historyAccountID, threadID: threadID,
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch where Self.isUnloadedThread(error) {
            // Its history stands; only the goal read needs a loaded thread, which an empty
            // account could not start. The way off that account must not depend on it.
        } catch {
            throw SessionAccountTransferError(.targetValidation, error.localizedDescription)
        }
    }

    /// Shared by ordinary account switches, GlobalSTOP and a closed tile's retarget: validate/save,
    /// never stop or start.
    func persistStoppedAccount(
        _ configured: WorkspaceSession,
        replacing source: WorkspaceSession,
        validate: () async throws -> Void,
    ) async throws {
        // Close the passive-attach path before persistence yields; rollback also needs a fresh launch.
        runtimeStore.invalidateStoppedLaunch(source.id)
        replaceWorkspaceSession(configured)
        do {
            guard await persistSessionsAndTiles() else {
                throw SessionAccountTransferError(
                    .targetPersistence, SessionCommandUIError.persistenceUnavailable.localizedDescription,
                )
            }
            try await validate()
        } catch {
            if let current = windowRegistry.hotSession(for: source.id),
               CockpitSessionReopenControl.mayRollback(
                   configured, current: current, running: !allowsStoppedAccountInspection(current),
               ) {
                replaceWorkspaceSession(source)
                guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
            }
            throw error
        }
    }

    /// A sleep record binds the original's account, model and permissions; a switch underneath it
    /// leaves a record whose anchor no wake or reopen can match again, so the tile stays asleep for
    /// good. A start whose outcome is still open may yet spawn on the old binding. Either session
    /// wakes or settles first and switches afterwards.
    /// Only `switchSleepingSessionForQuota` switches under a sleep, and it moves the record along.
    static func resourcesHoldRuntimeSwitch(_ id: SessionID, resources: CockpitResourceComposition = .shared) -> Bool {
        guard !resources.isStartUnknown(id) else { return true }
        guard resources.blocksPassiveRestore(id) else { return false }
        return !(CockpitSleepRebind.inFlight.contains(id) && resources.sleeps[id]?.phase == .sleeping
            && !resources.unreadableSleepIDs.contains(id))
    }

    static func requireAwakeForRuntimeSwitch(
        _ id: SessionID, resources: CockpitResourceComposition = .shared,
    ) throws {
        try CockpitRuntimeSwitchTransactions.requireReleased(id)
        guard !resourcesHoldRuntimeSwitch(id, resources: resources) else {
            throw SessionAccountTransferError(
                .sourceValidation, "Die Session schläft oder ihr Start ist ungeklärt; erst aufwecken, dann wechseln.",
            )
        }
    }

    func allowsStoppedAccountInspection(_ source: WorkspaceSession) -> Bool {
        let lifecycle = runtimeStore.runtime(for: source.id)?.lifecycle
        // Local state is only a veto; retained/owned process absence is checked separately.
        guard lifecycle?.isRunning != true, lifecycle?.processIdentifier == nil, lifecycle?.state != .starting,
              !CockpitRestoreInFlight.sessions.contains(source.id),
              CockpitSessionReopenControl.openingTargets[source.id] == nil,
              !CockpitClaudeMigration.inFlight.contains(source.id) else { return false }
        if case .stopping = lifecycle?.state {
            return false
        }
        return true
    }

    private func configureStoppedCoordinator(
        _ changes: BulkRuntimeControlRequest, permit: CockpitStoppedConfigurationPermit,
    ) async throws -> BulkRuntimeControlReceipt {
        guard let orchestration, let commands = sessionCommands,
              let accountID = orchestration.state.settings.orchestratorAccountID,
              let model = orchestration.state.settings.modelStrategy.selection,
              model.effectiveProvider == .codex, orchestration.isPaused else {
            throw SessionAccountTransferError(
                .sourceValidation, "Pausierte native Codex-Koordinatorbindung unbestätigt.",
            )
        }
        let previous = orchestration.state.settings
        let current = SessionRuntimeTarget(
            provider: .codex, accountID: accountID, model: model.model, reasoningEffort: model.reasoningEffort,
        )
        let target = try changes.target(from: current, resolver: runtimeControlResolver)
        try await validateStoppedTarget(current: current, target: target) {
            try CockpitGlobalStopPolicy.shared.requireStoppedConfiguration(permit)
        }
        if let threadID = previous.orchestratorThreadID {
            _ = try await commands.validateHistoryBinding(
                accountID: target.accountID, historyAccountID: previous.orchestratorHistoryAccountID ?? accountID,
                threadID: threadID,
            )
        }
        try CockpitGlobalStopPolicy.shared.requireStoppedConfiguration(permit)
        guard orchestration.state.settings == previous else {
            throw SessionAccountTransferError(.sourceValidation, "Die ursprüngliche Koordinatorbindung wurde geändert.")
        }
        try await orchestration.adoptTransferredCoordinator(
            from: accountID, to: target.accountID, threadID: previous.orchestratorThreadID,
            model: .init(model: target.model, reasoningEffort: target.reasoningEffort ?? model.reasoningEffort),
            preserveModelStrategy: changes.model == nil && changes.reasoningEffort == nil,
            permissions: changes.changesPermissions
                ? changes.permissions(from: previous.coordinatorPermissions ?? .restrictiveFallback) : nil,
        )
        try CockpitGlobalStopPolicy.shared.requireStoppedConfiguration(permit)
        return .init(subject: .coordinator, outcome: .applied, source: current, target: target)
    }

    private func validateStoppedTarget(
        current: SessionRuntimeTarget, target: SessionRuntimeTarget, authorize: () throws -> Void,
    ) async throws {
        guard current.provider == .codex, target.provider == .codex else {
            throw SessionAccountTransferError(.targetValidation, "Konfiguration benötigt zwei native Codex-Accounts.")
        }
        guard let sourceAccount = accountController.accounts.first(where: { $0.id == current.accountID }),
              let targetAccount = accountController.accounts.first(where: { $0.id == target.accountID }) else {
            throw SessionAccountTransferError(
                .targetValidation, SessionCommandError.accountUnavailable.localizedDescription,
            )
        }
        guard (sourceAccount.usageProvider ?? .codex) == .codex,
              (targetAccount.usageProvider ?? .codex) == .codex,
              targetAccount.status.permitsSessionCreation else {
            throw SessionAccountTransferError(
                .targetValidation, "Vorhandene Profile erlauben diesen nativen Codex-Start nicht.",
            )
        }
        let models = await loadRuntimeModels(target.accountID)
        try authorize()
        guard models.contains(where: {
            $0.id == target.model && (target.reasoningEffort.map($0.efforts.contains) ?? true)
        }) else {
            throw SessionAccountTransferError(.targetValidation, "Zielmodell oder gewählte Denkstufe nicht verfügbar.")
        }
    }
}
