import CompanionAPI
import CoreDomain
import OrchestrationFeature
import SwiftUI

extension CockpitRootView {
    /// The sessions, links and events the web dashboard's graph and the progress inspector are built from
    /// (the model of the former native canvas). Captured from state the Cockpit already keeps; nothing here
    /// starts a process or reads a file. The sessions are the open ones `cockpit_sessions` lists
    /// (`openSessions`), so every reader counts the same. `query` is the window's search unless a caller
    /// without a window passes its own (the web feed: none).
    func canvasInput(facts: CockpitSessionPresentationFacts, query: String? = nil) -> CanvasGraphInput {
        let sessions = WorkspaceSessionFilter.apply(
            to: openSessions(), destination: .allProjects, query: query ?? searchText,
        )
        let context = canvasLiveContext(facts: facts)
        let links = CockpitWorkerLinks.shared
        let shown = Set(sessions.map(\.id))
        return CanvasGraphInput(
            sessions: sessions.map { canvasSession($0, context: context) },
            workerLinks: links.links,
            pendingApprovals: links.approvals.count,
            overlaps: CockpitParallelWork.overlaps.filter { shown.contains($0.first) && shown.contains($0.second) },
            orchestrator: orchestration.map { controller in
                CanvasOrchestrator(
                    model: controller.state.settings.modelStrategy.selection?.model,
                    isPaused: controller.isPaused, isEvaluating: controller.isEvaluating,
                    supervised: controller.state.settings.selectedSessions.map(\.sessionID),
                )
            },
            jev: canvasJevProjection,
            bubbleCandidates: canvasBubbleCandidates,
            projectPaths: Dictionary(
                projectController.projects.map { ($0.id, $0.canonicalPath) }, uniquingKeysWith: { first, _ in first },
            ),
            projectTitles: Dictionary(
                projectController.projects.map { ($0.id, $0.name) },
                uniquingKeysWith: { first, _ in first },
            ),
            events: canvasEvents(titles: Dictionary(
                sessions.map { ($0.id, $0.session) }, uniquingKeysWith: { first, _ in first },
            )),
        )
    }

    private func canvasLiveContext(facts: CockpitSessionPresentationFacts) -> CanvasLiveContext {
        CanvasLiveContext(
            statuses: facts.statuses,
            signals: facts.signals,
            subagents: facts.subagents,
            questions: Dictionary(
                questionCenter.questions.map { ($0.sessionID, Self.canvasAsk($0)) },
                uniquingKeysWith: { first, _ in first },
            ),
            lastMessages: ClaudeActivityMonitor.shared.recentReplies.compactMapValues(\.last?.text)
                .merging(orchestration?.nativeLastMessages ?? [:]) { _, native in native },
            deepSeekAccounts: Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id)),
            tasks: Dictionary(
                (orchestration?.state.tasks ?? []).filter { !$0.isArchived }
                    .compactMap { task in task.responsibleSession.map { ($0.sessionID, task) } },
                uniquingKeysWith: { first, _ in first },
            ),
            live: orchestration?.liveSnapshots ?? [:],
        )
    }

    /// The timeline's events from the orchestrator's journal and notes, worker links, approvals
    /// and parallel-work reports.
    private func canvasEvents(titles: [SessionID: String]) -> [CanvasEvent] {
        let now = Date()
        let recent = now.addingTimeInterval(-CanvasEventBuilder.window)
        let state = orchestration?.state
        let decisions = (state?.journal ?? []).filter { $0.updatedAt >= recent }.map { decision in
            CanvasDecision(
                id: decision.actionID, session: decision.target.sessionID, kind: decision.actionKind,
                date: decision.updatedAt, summary: decision.deliveredInstruction ?? decision.proposal,
            )
        }
        let notes = (state?.chat ?? []).filter { $0.isCockpitEvent && $0.createdAt >= recent }
            .map { (id: $0.id, date: $0.createdAt, text: $0.text) }
        let links = CockpitWorkerLinks.shared
        return CanvasEventBuilder.events(
            decisions: decisions, notes: notes, links: links.links, approvals: links.approvals,
            overlaps: CockpitParallelWork.overlaps, overlapSeen: CockpitParallelWork.reported.mapValues(\.at),
            titles: titles, now: now,
        )
    }

    private func canvasProvider(_ session: WorkspaceSession, context: CanvasLiveContext) -> CanvasProvider {
        Self.canvasProvider(session, deepSeekAccounts: context.deepSeekAccounts)
    }

    /// The canvas, the Leitstand and the WebCockpit name a session's provider from the same rule as
    /// the inventory (TC#323); an Antigravity tile is never "Codex".
    static func canvasProvider(_ session: WorkspaceSession, deepSeekAccounts: Set<AccountID>) -> CanvasProvider {
        CanvasProvider(CockpitInventory.providerID(session, deepSeekAccountIDs: deepSeekAccounts))
    }

    private func canvasSession(_ session: WorkspaceSession, context: CanvasLiveContext) -> CanvasSessionInput {
        let task = context.tasks[session.id]
        let live = context.live[session.id]
        let role = CockpitSessionRoles.shared.role(for: session.id)
        let shared = context.statuses[session.id] ?? .checking
        let provider = canvasProvider(session, context: context)
        let model = session.displayModel(live: live?.configuredModel?.model, snapshot: task?.snapshot.model)
        let runtime = SessionRuntimeMonitor.shared.info(for: session.id)
        let effort = runtime?.effort ?? live?.configuredModel?.reasoningEffort
            ?? (["Standard", ""].contains(session.reasoning) ? nil : session.reasoning)
        let goal = task.map(\.source.goal) ?? (session.isClaudeSession ? CockpitClaudeGoals.goal(for: session.id) : nil)
        return CanvasSessionInput(
            id: session.id, projectID: session.projectID, project: session.project, title: session.session,
            provider: provider, model: runtime?.model
                ?? (session.isClaudeSession ? ClaudeSessionSupport.title(for: model)
                    : modelTitle(model, accountID: session.accountID)),
            reasoningEffort: effort, runtimeDetail: runtime?.detail ?? effort,
            account: session.account, roleName: role?.name,
            roleColor: role?.color, status: CanvasSessionStatus(shared), shared: shared,
            goal: goal.flatMap { $0.isEmpty ? nil : $0 },
            quotaRemaining: canvasQuota(session),
            tokensUsed: live?.nativeGoalUsage?.tokensUsed,
            subagents: Self.canvasSubagents(context.subagents[session.id]), isSupervised: task != nil,
            stateLine: CanvasStateLine.resolve(
                status: shared, step: task?.snapshot.currentStep, blocker: task?.snapshot.blocker?.summary,
            ),
            goalProgress: live?.nativeGoalUsage.flatMap { usage in
                usage.tokenBudget.flatMap { $0 > 0 ? min(1, Double(usage.tokensUsed) / Double($0)) : nil }
            },
            isTurnActive: context.signals[session.id]?.activity == .working,
            hasActiveWork: context.signals[session.id].map {
                $0.activity.isBusy || $0.activeSubagents > 0 || $0.backgroundTasks > 0 || $0.activeWorkers > 0
            } ?? false,
            isProcessRunning: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
            question: context.questions[session.id].map { CockpitQuestionText($0, dropsOptionLines: true).ask },
            approval: ClaudePermissionApprovals.shared.pending[session.id].flatMap { $0.isQuestion ? nil : $0.summary },
            waitingSince: shared == .waiting ? CockpitQuestionLoop.waitingSince[session.id] : nil,
            lastMessage: context.lastMessages[session.id],
            checklist: CanvasChecklistText.shown(SessionChecklistMonitor.shared.lists[session.id]),
        )
    }
}

/// Lookups built once per canvas refresh instead of once per session.
private struct CanvasLiveContext {
    let statuses: [SessionID: SessionStatus]
    let signals: [SessionID: SessionStatus.Signals]
    let subagents: [SessionID: SessionSubagentSummary]
    let questions: [SessionID: String]
    let lastMessages: [SessionID: String]
    let deepSeekAccounts: Set<AccountID>
    let tasks: [SessionID: OrchestrationTask]
    let live: [SessionID: OrchestrationRuntimeSnapshot]
}

extension CockpitRootView {
    /// A dialog's card on the canvas names its step: "Frage 1/2 · Domain: Welche Domain?".
    static func canvasAsk(_ question: CockpitQuestion) -> String {
        let ask = question.presentedText.ask
        return question.dialogTitle.map { $0 + ": " + ask } ?? ask
    }
}
