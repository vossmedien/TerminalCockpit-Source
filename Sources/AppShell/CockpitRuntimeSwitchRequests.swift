import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    /// Switch requests written while the app ran or was closed (`runtime-switch`).
    @discardableResult
    func runRuntimeSwitchRequests() async -> Bool {
        guard isPrimaryWindow, !recoveryDecisionGate.holdsAutomaticWork else { return true }
        let inbox = DelegationInbox.standard
        let requests = await CockpitSupersededGuard.shared.pendingRuntimeSwitchRequests(in: inbox)
        for request in requests {
            // Right after launch the tiles may not be restored yet; a request waits for them.
            if request.session != RuntimeSwitchRequest.coordinator, workspaceSessions.isEmpty {
                continue
            }
            guard CockpitRuntimeSwitchQueue.requests[request.id] == nil, await Task.detached(
                priority: .utility, operation: { (try? inbox.claimRuntimeSwitchRequest(request)) == true },
            ).value else { continue }
            // Its own task: the loop slot is abandoned (and cancelled) after 300 s, which cut 087 and
            // 092 off mid-handover. The slot returns at once; the next request needs no wait either.
            CockpitRuntimeSwitchQueue.start(request.id) {
                let result = await CockpitRuntimeSwitchTransactions.$requestID.withValue(UUID(uuidString: request.id)) {
                    await authorizedRuntimeSwitch(request) { await performRuntimeSwitchRequest(request) }
                }
                CockpitOrchestrationLog.logger.notice(
                    "runtime switch \(request.id, privacy: .public): \(result.applied)/\(result.total)",
                )
                await persistRuntimeControlResult(result, inbox: inbox)
            }
        }
        let goals = await runSessionGoalRequests(inbox)
        let dialogs = await runDialogAnswerRequests(inbox)
        let releases = await runProjectStopReleaseRequests(inbox)
        let reserves = await runAccountReserveRequests(inbox)
        return !requests.isEmpty || goals || dialogs || releases || reserves
    }

    /// Goals set by code; a tile that is not open or running waits like a switch request does.
    @discardableResult
    func runSessionGoalRequests(_ inbox: DelegationInbox) async -> Bool {
        let requests = await Task.detached(priority: .utility) { inbox.pendingSessionGoalRequests() }.value
        for request in await goalRequestsToClaim(requests, inbox: inbox) {
            await processClaimedGoalRequest(request, inbox: inbox)
        }
        return !requests.isEmpty
    }

    private func processClaimedGoalRequest(
        _ request: CockpitInboxFeature.SessionGoalRequest, inbox: DelegationInbox,
    ) async {
        guard !bulkRuntimeSessions.isEmpty, !goalRequestWaits(request), await Task.detached(
            priority: .utility, operation: { (try? inbox.claimSessionGoalRequest(request)) == true },
        ).value, await takesSessionGoalSet(request, inbox: inbox) else { return }
        let resolved = runningGoalTile(request.session)
        guard let session = resolved.session else {
            await persistGoalRuntimeResult(request, applied: 0, line: resolved.line ?? "", inbox: inbox)
            return
        }
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        guard !isGoalFreeRole(session.id) else {
            await persistGoalRuntimeResult(
                request, applied: 0, line: "\(label): \(CockpitGoalFreeRoles.refusal)", inbox: inbox,
            )
            return
        }
        let scopeStopped = CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID)
        if scopeStopped, !session.isClaudeSession {
            let line = String(localized: "\(label): Bereich gestoppt, Ziel nicht gesetzt.", bundle: .main)
            await persistGoalRuntimeResult(request, applied: 0, line: line, inbox: inbox)
            return
        }
        guard await !refusesGoalOnReportedDelegation(request, session: session, label: label, inbox: inbox) else {
            return
        }
        if let stopped = await stoppedGoalResult(
            request, session: session, label: label, scopeStopped: scopeStopped, inbox: inbox,
        ) {
            await persistGoalRuntimeResult(request, applied: stopped.applied, line: stopped.line, inbox: inbox)
            return
        }
        startRunningSessionGoal(request, session: session, label: label, inbox: inbox)
    }

    /// A completion waits on the existing file lock off-main; contention never discards its result.
    func persistRuntimeControlResult(_ result: RuntimeSwitchResult, inbox: DelegationInbox) async {
        _ = await Task.detached(priority: .utility) { try? inbox.record(result) }.value
    }

    private func performRuntimeSwitchRequest(_ request: RuntimeSwitchRequest) async -> RuntimeSwitchResult {
        if let pauses = request.pausesCoordinator {
            return await performCoordinatorPauseRequest(request, pauses: pauses)
        }
        if let enabled = request.fastMode {
            return await performFastModeRequest(request, enabled: enabled)
        }
        if let cancelled = BulkRuntimeCancellation.shared.result(of: request) {
            return cancelled
        }
        let changes: BulkRuntimeControlRequest
        let ids: [SessionID]
        do {
            (ids, changes) = try runtimeSwitchScope(request)
        } catch {
            return .init(requestID: request.id, applied: 0, total: 0, lines: [error.localizedDescription])
        }
        if let empty = Self.emptySwitchScopeResult(request, ids: ids) {
            return empty
        }
        if let refusal = applyRuntimeSwitchLatch(request, ids: ids) {
            return .init(requestID: request.id, applied: 0, total: ids.count, lines: [refusal])
        }
        // The gate decides again before every tile's effect and before the coordinator's.
        let admitted = runtimeSwitchStillAdmitted(request)
        if request.includesCoordinator {
            let progress = RuntimeSwitchProgress(requestID: request.id, total: ids.count + 1)
            progress.began(String(localized: "Koordinator", bundle: .main))
            await progress.flush()
        }
        return await coordinatorFirstRuntimeSwitch(
            request, coordinator: request.includesCoordinator, tiles: ids.count, admitted: admitted,
        ) {
            await switchRequestedTiles(ids, changes: changes, request: request, admitted: admitted)
        }
    }

    /// The same batch path as the sheet; its live receipt names queued and running tiles.
    private func switchRequestedTiles(
        _ ids: [SessionID], changes: BulkRuntimeControlRequest, request: RuntimeSwitchRequest,
        admitted: @escaping @MainActor @Sendable () throws -> Void,
    ) async -> ([BulkRuntimeControlReceipt], [String]) {
        let reason = String(localized: "Laufzeitwechsel per cockpit_runtime_switch", bundle: .main)
        let progress = RuntimeSwitchProgress(requestID: request.id, total: ids.count)
        if !ids.isEmpty {
            let tileWord = ids.count == 1 ? "Kachel" : "Kacheln"
            progress.waiting("Wartet auf Turnende bzw. Start des Laufzeitwechsels (\(ids.count) \(tileWord)).")
        }
        let receipts = await CockpitTilePredecessors.switching(ids, reason: reason) {
            await switchSessions(
                ids, changes: changes, userInitiated: true,
                began: { progress.began(bulkSubjectName($0)) }, waiting: { progress.waiting($0) },
                authorize: admitted, report: { progress.received($0, line: bulkReceiptText($0)) },
            )
        }
        await progress.flush()
        return (receipts, progress.finishedLines)
    }

    private func performFastModeRequest(
        _ request: RuntimeSwitchRequest, enabled: Bool,
    ) async -> RuntimeSwitchResult {
        guard request.session == RuntimeSwitchRequest.coordinator,
              request.provider == nil, request.account == nil, request.model == nil, request.reasoning == nil
        else {
            return .init(
                requestID: request.id, applied: 0, total: 1,
                lines: [String(localized: "Fast-Modus ändert nur den unveränderten Codex-Koordinator.", bundle: .main)],
            )
        }
        let (line, applied) = await switchCoordinatorFastMode(enabled)
        return .init(requestID: request.id, applied: applied ? 1 : 0, total: 1, lines: [line])
    }

    /// An empty scope is a finished job, not a running one: it used to stay `running` forever.
    nonisolated static func emptySwitchScopeResult(
        _ request: RuntimeSwitchRequest, ids: [SessionID],
    ) -> RuntimeSwitchResult? {
        guard ids.isEmpty, !request.includesCoordinator else { return nil }
        return .init(
            requestID: request.id, applied: 0, total: 0,
            lines: [String(localized: "Keine Kachel im Auftrag; nichts umgestellt.", bundle: .main)],
        )
    }

    /// Uses the existing coordinator writer only; it must not create, resume, or transfer a thread.
    private func switchCoordinatorFastMode(_ enabled: Bool) async -> (String, Bool) {
        let permit: CockpitGlobalStopPermit
        do {
            permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
            guard let orchestration, let connector = orchestrationConnector,
                  let account = orchestration.state.settings.orchestratorAccountID,
                  let thread = orchestration.state.settings.orchestratorThreadID,
                  orchestration.state.settings.modelStrategy.selection?.effectiveProvider != .claudeCode
            else { throw NativeControlError("Der Codex-Koordinator ist nicht mit einem nativen Thread verbunden.") }
            let binding = (account, thread)
            try await connector.updateCoordinatorFastMode(
                accountID: account, threadID: thread, enabled: enabled,
                authorize: { @MainActor in
                    try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                    guard orchestration.state.settings.orchestratorAccountID == binding.0,
                          orchestration.state.settings.orchestratorThreadID == binding.1,
                          orchestration.state.settings.modelStrategy.selection?.effectiveProvider != .claudeCode
                    else { throw OrchestrationError.permissionChanged }
                },
            )
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            guard orchestration.state.settings.orchestratorAccountID == binding.0,
                  orchestration.state.settings.orchestratorThreadID == binding.1
            else { throw OrchestrationError.stale }
            return (
                String(
                    localized: enabled ? "Koordinator: Fast-Modus an." : "Koordinator: Fast-Modus aus.",
                    bundle: .main,
                ),
                true,
            )
        } catch {
            return ("Orchestrator: \(error.localizedDescription)", false)
        }
    }

    /// An unchanged choice stays untouched: a Claude coordinator's switch always opens a new conversation.
    func switchCoordinator(_ request: RuntimeSwitchRequest, pinsRoutineModel: Bool = true) async -> (String, Bool) {
        let current = orchestration?.state.settings.modelStrategy.selection
        let provider = request.provider.flatMap { try? RuntimeControlResolver.provider(named: $0) }
        let keepsProvider = provider == nil || (provider == .claude) == (current?.effectiveProvider == .claudeCode)
        if keepsProvider, request.account == nil, request.model ?? current?.model == current?.model,
           request.reasoning ?? current?.reasoningEffort == current?.reasoningEffort {
            if pinsRoutineModel, request.model != nil, await pinRoutineModel() {
                let line = String(
                    localized: "Koordinator: Routine-Bewertungen nutzen jetzt dasselbe Modell.",
                    bundle: .main,
                )
                return (line, true)
            }
            return (String(localized: "Koordinator: unverändert.", bundle: .main), false)
        }
        let action = OrchestratorAction(
            kind: .switchRuntime, provider: request.provider, account: request.account, model: request.model,
            reasoning: request.reasoning,
        )
        do {
            let line = try await controlCoordinator(coordinatorAction(for: action), isManualConfiguration: true)
            if pinsRoutineModel, request.model != nil {
                _ = await pinRoutineModel()
            }
            return (line, true)
        } catch {
            return (String(localized: "Koordinator: \(error.localizedDescription)", bundle: .main), false)
        }
    }

    /// A model named explicitly for the coordinator also answers its routine assessments.
    private func pinRoutineModel() async -> Bool {
        guard let orchestration, let selection = orchestration.state.settings.modelStrategy.selection,
              orchestration.state.settings.routineModel != selection else { return false }
        var settings = orchestration.state.settings
        settings.routineModel = selection
        guard await orchestration.updateSettings(settings) else { return false }
        return orchestration.state.settings.routineModel == selection
    }

    private func runtimeSwitchScope(_ request: RuntimeSwitchRequest) throws
        -> ([SessionID], BulkRuntimeControlRequest) {
        var account: AccountID?
        if let value = request.account {
            guard let uuid = UUID(uuidString: value) else {
                throw NativeControlError("Account-ID \(value) ist keine UUID; nichts umgestellt.")
            }
            account = AccountID(rawValue: uuid)
        }
        let changes = BulkRuntimeControlRequest(
            provider: request.provider.map(RuntimeProviderID.init(rawValue:)), accountID: account,
            model: request.model, reasoningEffort: request.reasoning,
        )
        let ids = try supersededSwitchScope(revivedIDs(Self.runtimeSwitchScopeIDs(
            request, sessions: allWorkspaceSessions, runningIDs: bulkRuntimeSessions.map(\.id),
            projectLeadIDs: bulkProjectLeadSessionIDs,
        )), named: !RuntimeSwitchRequest.isScopeWord(request.session))
        if !RuntimeSwitchRequest.isScopeWord(request.session), let id = ids.first {
            _ = try bulkRuntimeSource(id, changes: changes)
        }
        return (ids, changes)
    }

    nonisolated static func runtimeSwitchScopeIDs(
        _ request: RuntimeSwitchRequest, sessions: [WorkspaceSession], runningIDs: [SessionID],
        projectLeadIDs: Set<SessionID>,
    ) throws -> [SessionID] {
        switch request.session.lowercased() {
        case RuntimeSwitchRequest.allSessions: runningIDs
        case RuntimeSwitchRequest.coordinator: []
        case RuntimeSwitchRequest.projectLeads: sessions.map(\.id).filter(projectLeadIDs.contains)
        default: try [TileReference.resolve(request.session, among: sessions)]
        }
    }
}

private extension RuntimeSwitchRequest {
    var includesCoordinator: Bool {
        [Self.allSessions, Self.coordinator].contains(session.lowercased())
    }
}
