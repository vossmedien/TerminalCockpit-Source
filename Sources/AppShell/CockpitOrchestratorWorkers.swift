import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

@MainActor
enum CockpitOrchestratorWorkers {
    static let key = "cockpit.orchestrator.workers"

    static func remember(_ worker: OrchestratorWorker, delegation: String, defaults: UserDefaults = .cockpit) {
        var all = load(defaults)
        var value = worker
        // A handoff keeps this delegation's known retention history; nil legacy history stays nil.
        if let existing = all[delegation] {
            value.retainsPendingReportHistory = existing.retainsPendingReportHistory
        }
        all[delegation] = value
        save(all, defaults)
        if defaults === UserDefaults.cockpit, let tile = value.tile {
            CockpitRemoteWorkers.localTileMirror.set(value.placement == .local, for: SessionID(rawValue: tile))
        }
    }

    /// The record a report or an end belongs to. A worker's goes with it, so a second report is a
    /// real repeat; a chat's stays for its next milestone and stops counting as ending unreported.
    static func claim(_ delegation: String, defaults: UserDefaults = .cockpit) -> OrchestratorWorker? {
        var all = load(defaults)
        guard var worker = all[delegation] else { return nil }
        if worker.isChat == true {
            worker.startedAt = nil
            all[delegation] = worker
        } else {
            all.removeValue(forKey: delegation)
        }
        save(all, defaults)
        return worker
    }

    /// The records of a chat the user deleted.
    static func forget(tile: SessionID, defaults: UserDefaults = .cockpit) {
        save(load(defaults).filter { $0.value.tile != tile.rawValue }, defaults)
    }

    /// Records whose tile left the workspace, and legacy records without one, can never be claimed
    /// again: a report or an end needs the tile. A chat's record stays while its tile is live.
    /// An unclaimed record of a non-chat worker stays as well: `noticeEndedOrchestratorWorkers` still
    /// has to tell the chat that it ended, and only its claim closes the record.
    /// `keepingDelegations`: delegations whose report still waits; the entry is its recipient proof.
    @discardableResult
    static func retain(
        sessions: Set<SessionID>, keepingDelegations: Set<String> = [], defaults: UserDefaults = .cockpit,
    ) -> Int {
        let all = load(defaults)
        let kept = all.filter { id, worker in
            if keepingDelegations.contains(id) {
                return true
            }
            guard let tile = worker.tile else { return false }
            if sessions.contains(SessionID(rawValue: tile)) {
                return true
            }
            return worker.isChat != true && worker.startedAt != nil
        }
        guard kept.count != all.count else { return 0 }
        save(kept, defaults)
        return all.count - kept.count
    }

    static func all(_ defaults: UserDefaults = .cockpit) -> [String: OrchestratorWorker] {
        load(defaults)
    }

    /// Claude's own goal driver starts only after the journal observed the initial brief's turn.
    /// This preserves its provider path and never claims a Codex native Goal exists.
    static func restoreAcceptedGoal(_ record: NativeInstructionRecord, previous _: NativeInstructionReceipt? = nil) {
        let receipt = record.receipt
        // A lead never gets a native goal, also not from an older launch that still named one.
        if receipt.authorizationScope == ProjectLeadAssignment.instructionScope {
            return
        }
        guard let plan = receipt.launchPlan, plan.providerIdentifier == "claude", receipt.launchState == .bound,
              [.accepted, .resultSubmitted, .verified].contains(receipt.phase), receipt.nativeTurnID != nil,
              receipt.observedThreadID != nil else { return }
        let tile = receipt.target.sessionID
        let linked = CockpitWorkerLinks.shared.links[tile]?.handoff
        let own = all().values.first { $0.tile == tile.rawValue }?.handoff
        guard var binding = linked ?? own, binding.goalConfigured != true,
              binding.intentID == receipt.intentID, let goal = binding.goal,
              CockpitRootView.nativeInstructionPayloadDigest(payloadIdentity: "worker-goal/v1", text: goal)
              == plan.requestedGoalDigest,
              CockpitClaudeGoals.goal(for: tile).map({ $0 == goal }) ?? true else { return }
        CockpitClaudeGoals.set(goal, for: tile)
        binding.goalConfigured = true
        if var link = CockpitWorkerLinks.shared.links[tile] {
            link.handoff = binding
            CockpitWorkerLinks.shared.link(tile, link)
        } else {
            storeHandoff(binding, tile: tile.rawValue)
        }
    }

    /// Records the handoff on the worker of this tile, in the same defaults its readers use.
    static func storeHandoff(_ binding: WorkerHandoffBinding, tile: UUID, defaults: UserDefaults = .cockpit) {
        var workers = load(defaults)
        guard let key = workers.first(where: { $0.value.tile == tile })?.key else { return }
        workers[key]?.handoff = binding
        save(workers, defaults)
    }

    /// The last decoded value with its bytes: the ended-worker pass read the record once per worker
    /// and again after each decision (1704: `load` the largest part of `noticeEndedOrchestratorWorkers`).
    private static var decoded: (defaults: ObjectIdentifier, data: Data, value: [String: OrchestratorWorker])?

    private static func load(_ defaults: UserDefaults) -> [String: OrchestratorWorker] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        if let decoded, decoded.defaults == ObjectIdentifier(defaults), decoded.data == data {
            return decoded.value
        }
        let value = (try? JSONDecoder().decode([String: OrchestratorWorker].self, from: data)) ?? [:]
        decoded = (ObjectIdentifier(defaults), data, value)
        return value
    }

    private static func save(_ all: [String: OrchestratorWorker], _ defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: key)
        }
    }
}

extension CockpitRootView {
    /// A worker with a parent reports to that session; one without to the orchestrator's chat.
    func bindWorker(
        _ tile: SessionID, action: OrchestratorAction, parent: WorkspaceSession?, project: PersistedProject,
        delegation: String, place: (directory: String, branch: String?),
        handoff: WorkerHandoffBinding? = nil,
        retainsPendingReportHistory: Bool? = nil,
    ) {
        // The launch already refused an unknown provider; the link records what actually started.
        let provider = WorkerProvider(action.provider)?.rawValue ?? action.provider ?? ""
        guard let parent else {
            var worker = OrchestratorWorker(
                provider: provider, worktree: place.directory, branch: place.branch, tile: tile,
            )
            worker.retainsPendingReportHistory = retainsPendingReportHistory
            worker.handoff = handoff
            worker.taskClass = action.taskClass
            worker.placement = action.placement
            if action.kind == .startChat {
                worker.isChat = true
                worker.byOrchestrator = true
            }
            CockpitOrchestratorWorkers.remember(worker, delegation: delegation)
            // Before its brief is queued: the worker's first report must already find its binding.
            CockpitGlobalWorkerReceipt.bind(worker, delegation: delegation, projectID: project.id, goal: handoff?.goal)
            return
        }
        var link = WorkerLink(
            parent: parent.id, delegationID: delegation, provider: provider,
            worktree: place.branch == nil ? nil : place.directory, startedAt: Date(),
        )
        link.projectID = project.id
        link.branch = place.branch
        link.contract = action.contract
        link.handoff = handoff
        link.taskClass = action.taskClass
        link.placement = action.placement
        CockpitWorkerLinks.shared.link(tile, link)
    }

    /// A report without a worker link: an orchestrator worker's goes to the chat; a linked one that
    /// already reported is a repeat; anything else names an unknown delegation.
    func deliverUnlinkedReport(_ report: DelegationReport) async {
        let id = report.delegationID
        guard let worker = CockpitOrchestratorWorkers.claim(id) else {
            let known = CockpitWorkerLinks.shared.worker(for: id) != nil
            CockpitOrchestrationLog.logger
                .notice("delegation \(id, privacy: .public) \(known ? "repeat ignored" : "unknown", privacy: .public)")
            return
        }
        let outcome = report.outcome ?? .success
        let message = WorkerResultMessage.render(
            delegationID: id, provider: worker.provider, outcome: outcome, summary: report.summary,
            path: report.path ?? worker.place, nextStep: report.nextStep, inChat: worker.isChat == true,
        )
        await orchestration?.noteWorkerReport(
            message, sessionIDs: [worker.tile.map(SessionID.init(rawValue:))], visible: true,
        )
        CockpitOrchestrationLog.logger
            .notice(
                "delegation \(id, privacy: .public) reported \(outcome.rawValue, privacy: .public) to the orchestrator",
            )
    }

    /// A worker or chat of the orchestrator that stopped without a report reaches the chat once, as a
    /// linked one reaches its parent: one that exited, was closed or was lost on a restart before its
    /// brief is not silently gone. A worker's record goes; a chat's stays for later reports.
    func noticeEndedOrchestratorWorkers(
        in inbox: DelegationInbox = .standard, defaults: UserDefaults = .cockpit,
    ) async {
        guard didBootstrapWorkspace, isPrimaryWindow else { return }
        await noticeEndedOrchestratorWorkersPass(in: inbox, defaults: defaults)
    }

    /// The pass itself, without the window and bootstrap gate that only a running app can satisfy.
    func noticeEndedOrchestratorWorkersPass(
        in inbox: DelegationInbox = .standard, defaults: UserDefaults = .cockpit,
    ) async {
        let reads = EndedWorkerPassReads(workspaceSessions)
        for (id, worker) in CockpitOrchestratorWorkers.all(defaults) {
            guard let tile = worker.tile.map(SessionID.init(rawValue:)), let startedAt = worker.startedAt,
                  CockpitEndedWorkerBackoff.isDue(id) else {
                continue
            }
            // A restored tile not resumed yet has no runtime; only an exited or vanished one ended.
            if let intentID = worker.handoff?.intentID {
                // A reserved or uncertain scheduled tile is retained by its durable launch receipt.
                // A missing cache entry is not evidence that this binding may be discarded.
                do {
                    let record = try await NativeInstructionJournal.shared.lookup(intentID)
                    if CockpitScheduledWorkerLaunch.retains(worker, receipt: record?.receipt) {
                        continue
                    }
                } catch { continue }
            }
            let decision = await workerTerminalDecision(
                tile, delegation: id, handoff: worker.handoff, startedAt: startedAt,
                overdue: false, in: inbox, reads: reads,
            )
            CockpitEndedWorkerBackoff.note(decision, for: id)
            guard CockpitOrchestratorWorkers.all(defaults)[id] == worker else { continue }
            if decision == .missingHandback {
                CockpitWorkerRetention.note(id, "Natives Goal abgeschlossen; formaler Handback nicht belegt")
            }
            guard case let .report(outcome) = decision,
                  CockpitOrchestratorWorkers.claim(id, defaults: defaults) != nil else { continue }
            let message = WorkerResultMessage.render(
                delegationID: id, provider: worker.provider, outcome: outcome,
                summary: String(localized: "Der Worker wurde ohne Ergebnis beendet.", bundle: .main),
                path: worker.place, nextStep: nil, inChat: worker.isChat == true,
            )
            await orchestration?.noteWorkerReport(message, sessionIDs: [tile], visible: true)
            CockpitOrchestrationLog.logger.notice("delegation \(id, privacy: .public) orchestrator worker ended")
        }
    }

    func startDeferredWorker(
        _ action: OrchestratorAction, parent: WorkspaceSession?, project: PersistedProject, provider: WorkerProvider,
        accountID: AccountID, delegation: String, base: String, inChat: Bool, visible: Bool = false,
        launchPermit: CockpitGlobalStopPermit? = nil,
    ) async throws -> SessionID {
        let permit = try launchPermit ?? CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try CockpitScopeStopLatch.shared.requireAllowed(session: parent?.id, project: project.id)
        let (directory, branch) = try await workerDirectory(
            action, provider: provider, parent: parent, project: project, base: base, delegation: delegation,
            inChat: inChat, executionAccountID: accountID,
        )
        let tile = try await launchWorker(
            provider, project: project, directory: directory, preferring: parent,
            model: action.model, reasoning: action.reasoning, accountID: accountID, taskClass: action.taskClass,
            placement: action.placement,
            requirements: CockpitRemoteWorkers.requirements(for: action.contract, task: action.task),
            spendingDelegation: delegation,
            authorizeLaunch: {
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                try CockpitScopeStopLatch.shared.requireAllowed(session: parent?.id, project: project.id)
            },
        )
        titleWorker(tile, for: action)
        CockpitSessionRoles.shared.set(SessionRole(name: action.role ?? "Worker", color: .green), for: tile)
        announceBackgroundWorker(in: project, name: action.role ?? provider.title)
        let place = (directory: directory, branch: branch)
        bindWorker(
            tile, action: action, parent: parent, project: project, delegation: delegation, place: place,
            retainsPendingReportHistory: true,
        )
        await prepareWorkerInput(
            action, tile: tile, provider: provider, parent: parent, delegation: delegation,
            directory: directory, branch: branch, deferred: true,
        )
        await noteStarted(
            action.role ?? "Worker", provider: provider, project: project, visible: visible,
            delegation: delegation, directory: directory,
        )
        return tile
    }
}
