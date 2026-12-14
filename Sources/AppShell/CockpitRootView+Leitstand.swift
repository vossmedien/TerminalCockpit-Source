import BoardFeature
import CoreDomain
import Foundation
import LeitstandFeature
import LeitstandRelayAdapter
import PersistenceAPI

/// What the history events are compared against; nil until the first reading, which sends nothing.
struct LeitstandHistoryMemory {
    struct Asked {
        var at: Date
        var project: String
        var sessionID: String?
    }

    var questions: [String: Asked]?
    var workers: Set<SessionID>?
    var lastKPI = Date.distantPast
    /// The status chip's count of the last reading (`leitstandWaitingCount`).
    var waiting = 0
    var doneToday = 0
}

/// The web dashboard's feed (ADR 0064 point 3): delegates scheduling, revision gating, KPI minute
/// pacing, and event emission to `LeitstandSyncService`.
extension CockpitRootView {
    /// Every tick of the primary window's loop; a single-flight slot that waits for a pause in scrolling.
    func runLeitstandSlot() {
        let leitstand = CockpitLeitstand.shared
        guard LeitstandSetting.isEnabled || leitstand.state != .stopped else { return }
        leitstand.executor = { command in await executeLeitstand(command) }
        leitstand.onDemand = { Self.periodic("leitstand") { await publishLeitstand(force: true) } }
        Self.periodic("leitstand") {
            await leitstand.reconcile()
            await publishLeitstand()
        }
    }

    func publishLeitstand(force: Bool = false) async {
        await LeitstandSyncService.forWindow(windowRegistry).publish(
            force: force,
            dependencies: leitstandSyncDependencies(),
        )
    }

    /// "Wartet auf dich" counts what can be answered: session questions and "Bitte prüfen" with its
    /// verdict.
    static func leitstandWaitingCount(_ rows: [LeitstandQuestionRow]) -> Int {
        LeitstandSyncService.waitingCount(rows)
    }

    private func leitstandSyncDependencies() -> LeitstandSyncService.Dependencies {
        let leitstand = CockpitLeitstand.shared
        return .init(
            isOpen: { leitstand.isOpen },
            demandedAreas: { leitstand.demandedAreas },
            history: { leitstand.history },
            setHistory: { leitstand.history = $0 },
            reconcile: { await leitstand.reconcile() },
            publish: { area, rows in leitstand.publish(area, rows: rows) },
            sendKPI: { leitstand.send($0) },
            sendEvent: { leitstand.send($0) },
            releaseHistory: { CockpitCanvasArea.shared.releaseHistory() },
            revisions: { leitstandInputRevisions() },
            sessionPresentationFacts: { sessionPresentationFacts(now: $0) },
            canvasInput: { canvasInput(facts: $0, query: "") },
            sessionRows: { leitstandSessionRows($0, facts: $1) },
            graphRow: { leitstandGraphRow($0) },
            eventRows: { leitstandEventRows($0) },
            questionRows: { leitstandQuestionRows(now: $0) },
            boardRows: { leitstandBoardRows(now: $0) },
            taskRows: { leitstandTaskRows() },
            activityRows: { leitstandActivityRows(facts: $0) },
            usageRows: { leitstandUsageRows(now: $0) },
            statusRow: { leitstandStatusRow(sessions: $0, waiting: $1, doneToday: $2) },
            openEntries: { leitstandOpenEntries($0, now: $1) },
            loadCompletions: {
                guard let store = persistenceController.completionStore else { return nil }
                return try? await store.completions(WorkerCompletionQuery(limit: 200)).records
            },
            workerProject: { id in workspaceSessions.first { $0.id == id }?.project },
            deployRows: { await LeitstandDeployProbe.rows(now: $0) },
        )
    }

    private func leitstandInputRevisions() -> LeitstandSyncService.InputRevisions {
        .init(
            factsRevision: leitstandFactsRevision(),
            questionRevision: leitstandQuestionRevision(),
            boardRevision: leitstandBoardRevision(),
            orchestrationRevision: leitstandOrchestrationRevision(),
            usageRevision: leitstandUsageRevision(),
            statusRevision: leitstandStatusRevision(),
            completionRevision: leitstandCompletionRevision(),
        )
    }

    private func leitstandFactsRevision() -> Int {
        var hasher = Hasher()
        hasher.combine(CockpitSessionFactsStore.shared.revision)
        hasher.combine(CockpitSessionFactsInputs.untrackedRevision)
        hasher.combine(sessionGoalUIRevision)
        hasher.combine(orchestration?.stateChangeCount)
        hasher.combine(Self.leitstandMetadataRevision(
            agentModes: CockpitSessionAgentModes.shared.modes,
            links: CockpitWorkerLinks.shared.links,
            roles: CockpitSessionRoles.shared.roles,
        ))
        hasher.combine(CockpitCanvasArea.shared.history.rows.first?.entries.count)
        hasher.combine(workspaceSessions.count)
        for session in workspaceSessions {
            hasher.combine(session.id)
            hasher.combine(workspaceTiles.isVisible(session.id))
            let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
            hasher.combine(lifecycle?.isRunning)
            hasher.combine(lifecycle?.processIdentifier)
        }
        return hasher.finalize()
    }

    static func leitstandMetadataRevision(
        agentModes: [SessionID: NativeAgentMode],
        links: [SessionID: WorkerLink],
        roles: [SessionID: SessionRole],
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(agentModes.count)
        for id in agentModes.keys.sorted(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) {
            hasher.combine(id)
            hasher.combine(agentModes[id]?.rawValue)
        }
        hasher.combine(links.count)
        for id in links.keys.sorted(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) {
            guard let link = links[id] else { continue }
            hasher.combine(id)
            hasher.combine(link.delegationID)
            hasher.combine(link.reported)
            hasher.combine(link.reportedAt)
            hasher.combine(link.accepted)
            hasher.combine(link.outcome?.rawValue)
            hasher.combine(link.branch)
            hasher.combine(link.worktree)
            hasher.combine(link.handoff?.intentID)
            hasher.combine(link.handoff?.goalConfigured)
            hasher.combine(link.contract?.agentMode?.rawValue)
        }
        hasher.combine(roles.count)
        for id in roles.keys.sorted(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) {
            guard let role = roles[id] else { continue }
            hasher.combine(id)
            hasher.combine(role.name)
            hasher.combine(role.color.rawValue)
        }
        return hasher.finalize()
    }

    private func leitstandQuestionRevision() -> Int {
        var hasher = Hasher()
        hasher.combine(questionCenter.desk.count)
        for question in questionCenter.desk {
            hasher.combine(question.id)
            hasher.combine(question.completeText)
            hasher.combine(question.choices.count)
            hasher.combine(questionCenter.isDelivering(question.id))
        }
        let published = CockpitInboxHygieneClock.lastPublished ?? []
        hasher.combine(published.count)
        for entry in published {
            hasher.combine(entry.eventID)
            hasher.combine(entry.status)
            hasher.combine(entry.shortID)
        }
        return hasher.finalize()
    }

    private func leitstandBoardRevision() -> Int {
        let source = CockpitBoardOverviewSource.shared
        let intake = CockpitBoardIntake.shared
        var hasher = Hasher()
        hasher.combine(source.isConnected)
        hasher.combine(source.readFailed)
        hasher.combine(source.tokenRejected)
        hasher.combine(source.rateLimited)
        hasher.combine(source.rateLimitResetAt)
        hasher.combine(source.fetchedAt)
        hasher.combine(intake.waitingIntake.count)
        hasher.combine(intake.lastIntakeRunAt)
        hasher.combine(CockpitGlobalStopPolicy.shared.isStopped)
        hasher.combine(CockpitBoardComposition.shared.evidenceBoardID)
        hasher.combine(CockpitBoardPulse.shared.deliveryProofRevision)
        let entries = source.entries
        hasher.combine(entries.count)
        for entry in entries {
            hasher.combine(entry.item.reference)
            hasher.combine(entry.item.column.rawValue)
            hasher.combine(entry.changedAt)
            hasher.combine(entry.item.reviewRound)
            hasher.combine(entry.item.binding?.sessionID)
            hasher.combine(entry.item.labels.count)
            addLeitstandEvidence(entry.evidence, to: &hasher)
        }
        return hasher.finalize()
    }

    private func addLeitstandEvidence(_ evidence: BoardEvidence?, to hasher: inout Hasher) {
        hasher.combine(evidence?.currentCandidate)
        hasher.combine(evidence?.e2eCandidate)
        hasher.combine(evidence?.mergedToRemoteDefault)
        hasher.combine(evidence?.deliveredIn)
        hasher.combine(evidence?.deliveredAt)
        hasher.combine(evidence?.requiredStagesProven)
        hasher.combine(evidence?.userConfirmed)
        hasher.combine(evidence?.correctionRounds)
        hasher.combine(evidence?.briefingBody)
        hasher.combine(evidence?.completesTicket)
        hasher.combine(evidence?.acceptedWithoutVisibleCheck)
    }

    private func leitstandOrchestrationRevision() -> Int {
        var hasher = Hasher()
        hasher.combine(orchestration?.stateChangeCount)
        hasher.combine(orchestration?.isPaused)
        hasher.combine(orchestration?.state.settings.enabled)
        hasher.combine(orchestration?.state.settings.mode.rawValue)
        hasher.combine(projectController.projects.count)
        hasher.combine(workspaceSessions.count)
        hasher.combine(didBootstrapWorkspace)
        return hasher.finalize()
    }

    private func leitstandUsageRevision() -> Int {
        let bridge = CockpitUsageBridge.shared
        var hasher = Hasher()
        hasher.combine(bridge.observedAt)
        hasher.combine(bridge.activeAccountIDs.count)
        hasher.combine(bridge.claude.count)
        hasher.combine(bridge.controller?.isRefreshing)
        hasher.combine(accountController.accounts.count)
        return hasher.finalize()
    }

    private func leitstandStatusRevision() -> Int {
        var hasher = Hasher()
        hasher.combine(LeitstandSetting.mayAct)
        hasher.combine(recoveryDecisionGate.holdsAutomaticWork)
        hasher.combine(orchestration?.isPaused)
        hasher.combine(orchestration?.state.settings.enabled)
        hasher.combine(orchestration?.state.settings.mode.rawValue)
        return hasher.finalize()
    }

    private func leitstandCompletionRevision() -> Int {
        Self.leitstandCompletionDigest(
            inboxRevision: CockpitInboxSignal.revision,
            completionFeedRevision: CockpitCompletionFeed.shared.revision,
            orchestrationChangeCount: orchestration?.stateChangeCount,
            hasStore: persistenceController.completionStore != nil,
        )
    }

    static func leitstandCompletionDigest(
        inboxRevision: Int,
        completionFeedRevision: Int,
        orchestrationChangeCount: Int?,
        hasStore: Bool,
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(inboxRevision)
        hasher.combine(completionFeedRevision)
        hasher.combine(orchestrationChangeCount)
        hasher.combine(hasStore)
        return hasher.finalize()
    }
}
