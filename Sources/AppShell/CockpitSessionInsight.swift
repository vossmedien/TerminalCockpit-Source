import CockpitInboxFeature
import CoreDomain
import Foundation
import OpenCodeAdapter
import OrchestrationFeature
import ProjectFeature
import SessionInsightFeature

/// The open sessions as the MCP helpers read them (`cockpit_sessions`, `cockpit_note`): the app
/// publishes them to a small file beside the delegation inbox a few seconds after a change, and at
/// least once a minute, so a helper can tell a running Cockpit from a stale file.
@MainActor
enum CockpitSessionInsight {
    static var published: [SessionInsightEntry]?
    static var publishedTasks: [WorkflowTaskInsightEntry]?
    static var publishedAccounts: [AccountInsightEntry]?
    static var publishedTarget: [String?]?
    static var publishedCoordinator: OrchestrationCoordinatorSourceBinding?
    static var publishedCoordinatorAccess: OrchestrationSchedulingChatAccess?
    static var publishedAt = Date.distantPast
    static var failureLogged = false
    /// Notes from `cockpit_note` waiting for their target, the throttle and the refusal notices.
    static var desk = SessionNoteDesk()
    /// Targets a note is on its way to; one note per tile at a time.
    static var delivering = Set<SessionID>()
    static var capabilities = CapabilityTokens()
    static let appProcess = ProcessInfo.processInfo.processIdentifier
    static let appStartedAt = ProcessAncestry.startDate(of: ProcessInfo.processInfo.processIdentifier)

    /// Keep native Goal status distinct from session/PTY status; empty task goal never hides native goal.
    static func goalText(task: String?, native: String?) -> String? {
        let task = task?.trimmingCharacters(in: .whitespacesAndNewlines)
        return task?.isEmpty == false ? task : native
    }

    static func openCodeGoalText(_ goal: OpenCodeGoalState?) -> String? {
        goal.flatMap { SessionInsightEntry.oneLine("[Goal: \($0.status)] \($0.objective)") }
    }

    static func write(_ snapshot: SessionInsightSnapshot) async -> Bool {
        let written = await Task.detached(priority: .utility) {
            (try? SessionInsightStore(inbox: .standard).write(snapshot)) != nil
        }.value
        if !written, !failureLogged {
            failureLogged = true
            CockpitOrchestrationLog.logger.error("session insight snapshot not written")
        }
        return written
    }

    /// The chat at the top of a session's helper links (`parent`: the linked parent in the chats
    /// container, if any); a helper's helper still belongs to it. The bound only guards a loop.
    static func chat(of session: SessionID, parent: (SessionID) -> SessionID?) -> SessionID {
        var chat = session
        for _ in 0 ..< 8 {
            guard let next = parent(chat) else { break }
            chat = next
        }
        return chat
    }
}

extension CockpitRootView {
    func publishSessionInsight(now: Date = Date()) async {
        let accessBefore = orchestration?.currentSchedulingChatAccess()
        let coordinator = await currentScheduleCoordinatorSource()
        let access = accessBefore == orchestration?.currentSchedulingChatAccess() ? accessBefore : nil
        var entries = await refreshedSessionInsightEntries()
        let capabilityKeyID = CockpitSessionInsight.capabilities.publish(&entries, now: now)
        let tasks = workflowTaskInsightEntries()
        let accounts = accountInsightEntries(now: now)
        await publishAccountInfo(now: now)
        let enabled = orchestration?.state.settings.enabled == true
        let target = insightTarget(enabled: enabled)
        guard entries != CockpitSessionInsight.published
            || tasks != CockpitSessionInsight.publishedTasks
            || accounts != CockpitSessionInsight.publishedAccounts
            || target != CockpitSessionInsight.publishedTarget
            || coordinator != CockpitSessionInsight.publishedCoordinator
            || access != CockpitSessionInsight.publishedCoordinatorAccess
            || now.timeIntervalSince(CockpitSessionInsight.publishedAt) >= SessionInsightSnapshot.rewriteInterval
        else { return }
        var snapshot = SessionInsightSnapshot(
            writtenAt: now, appProcess: CockpitSessionInsight.appProcess,
            appStartedAt: CockpitSessionInsight.appStartedAt, sessions: entries,
        )
        snapshot.workflowTasks = tasks
        snapshot.accounts = accounts
        snapshot.capabilityKeyID = capabilityKeyID
        snapshot.orchestratorMessagingVersion = 1
        snapshot.orchestratorAccountID = target[0]
        snapshot.orchestratorThreadID = target[1]
        snapshot.coordinatorSource = coordinator
        snapshot.coordinatorSchedulingAccess = access
        await ExternalAgentControlSetting.apply(to: &snapshot)
        guard await CockpitSessionInsight.write(snapshot) else { return }
        CockpitSessionInsight.published = entries
        CockpitSessionInsight.publishedTasks = tasks
        CockpitSessionInsight.publishedAccounts = accounts
        CockpitSessionInsight.publishedTarget = target
        CockpitSessionInsight.publishedCoordinator = coordinator
        CockpitSessionInsight.publishedCoordinatorAccess = access
        CockpitSessionInsight.publishedAt = now
    }

    private func insightTarget(enabled: Bool) -> [String?] {
        [
            enabled ? orchestration?.state.settings.orchestratorAccountID?.rawValue.uuidString : nil,
            // Agent messages bind to this target; a local coordinator has no native thread to load.
            enabled ? orchestration?.coordinatorMessageThread : nil,
            // Change detection only: a toggled setting republishes at once.
            ExternalAgentControlSetting.isOn ? "external-control" : nil,
        ]
    }

    private func refreshedSessionInsightEntries() async -> [SessionInsightEntry] {
        // This publisher has its own loop slot: slow Codex RPCs must not stall plugin reads.
        CockpitNativeGoalObservation.updateVisibleRunning(
            workspaceSessions, tiles: workspaceTiles, runtimeStore: runtimeStore,
        )
        await CockpitNativeGoalObservation.captureOpenCode()
        return sessionInsightEntries()
    }

    /// Reuses the portfolio projection, retaining archived history and empty assignments separately.
    func workflowTaskInsightEntries() -> [WorkflowTaskInsightEntry] {
        guard let orchestration else { return [] }
        let context = WorkflowPortfolioContext(
            projects: projectController.projects, sessions: workspaceSessions,
            present: didBootstrapWorkspace ? presentSessionIDs() : nil,
            coordinatorThread: orchestration.state.settings.orchestratorThreadID,
        )
        let launches = CockpitSessionInsight.launches(
            links: CockpitWorkerLinks.shared.links, workers: Array(CockpitOrchestratorWorkers.all().values),
        )
        return WorkflowTaskProjectionMemo.make(state: orchestration.state).map { row in
            var entry = WorkflowTaskInsightEntry(
                id: row.id.rawValue.uuidString.lowercased(),
                projectIDs: context.projectIDs(row).map { $0.rawValue.uuidString.lowercased() }.sorted(),
                origin: row.origin.rawValue, objective: row.task.source.goal,
                sourceReference: row.task.source.reference, contractRevision: row.contractRevision,
                phase: row.phase.rawValue, criteria: row.criteria.map {
                    .init(id: $0.id, title: $0.definition.title, status: $0.status.rawValue)
                }, packageStatuses: row.packages.map(\.status.rawValue),
                snapshotCapturedAt: row.task.snapshot.capturedAt, snapshotIsFresh: row.task.snapshot.isFresh,
            )
            entry.sourceRevision = row.task.source.revision
            entry.nativeGoalCreatedAt = row.task.source.nativeGoalCreatedAt
            entry.sessionID = row.owner?.sessionID.rawValue.uuidString.lowercased()
            entry.accountID = row.owner?.accountID.rawValue.uuidString.lowercased()
            entry.threadID = row.owner?.threadID
            entry.archivedAt = row.task.archivedAt
            entry.decision = row.decision
            entry.presence = context.presence(row).rawValue
            entry.orphanArchiveReason = row.task.orphanArchive?.reason
            entry.handoverLeadSessionID = row.task.handover?.lead.sessionID.rawValue.uuidString.lowercased()
            let names = context.projectNames(row)
            entry.projectNames = names.isEmpty ? nil : names
            let launch = row.owner.flatMap { launches[$0.sessionID] }
            entry.sessionCreatedAt = launch?.startedAt
            entry.firstPrompt = CockpitSessionInsight.firstLine(
                launch?.goal ?? context.session(row).flatMap { sessionCatalogController.reference(for: $0)?.lastTask },
            )
            return entry
        }
    }

    /// The open sessions `cockpit_sessions`, Lagebild and Canvas count: open tiles and running hidden ones.
    func openSessions() -> [WorkspaceSession] {
        let visible = Set(workspaceTiles.visibleSessions(in: workspaceSessions).map(\.id))
        return workspaceSessions.filter {
            visible.contains($0.id) || runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
        }
    }

    func sessionInsightEntries() -> [SessionInsightEntry] {
        let sessions = openSessions()
        guard !sessions.isEmpty else { return [] }
        let deepSeek = Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id))
        // One coherent snapshot; resolving each row separately would walk the whole workspace again.
        let statuses = sessionPresentationFacts().statuses
        let leads = Set((orchestration?.state.settings.projectLeads ?? []).map(\.sessionID))
        let titleCounts = SessionDisplayName.titleCounts(workspaceSessions)
        // Preserve the first active task in source order without rescanning the inventory per row.
        var tasks: [SessionID: OrchestrationTask] = [:]
        for task in orchestration?.state.tasks ?? [] where !task.isArchived {
            if let id = task.responsibleSession?.sessionID, tasks[id] == nil {
                tasks[id] = task
            }
        }
        return sessions.map { session in
            let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
            var entry = insightEntry(
                session, process: lifecycle?.isRunning == true ? lifecycle?.processIdentifier : nil,
                status: statuses[session.id] ?? .checking,
                isDeepSeek: deepSeek.contains(session.accountID), task: tasks[session.id], titleCounts: titleCounts,
            )
            entry.processRunning = lifecycle?.isRunning == true
            entry.projectLeadBindingID = leads.contains(session.id) ? currentExternalNoteLeadBindingID(session) : nil
            return entry
        }
    }

    private func insightEntry(
        _ session: WorkspaceSession, process: Int32?, status: SessionStatus, isDeepSeek: Bool,
        task: OrchestrationTask?, titleCounts: [String: Int],
    ) -> SessionInsightEntry {
        let live = orchestration?.liveSnapshots[session.id]
        let model = session.displayModel(live: live?.configuredModel?.model, snapshot: task?.snapshot.model)
        let provider = ClaudeSessionSupport.insightProvider(session, model: model, isDeepSeek: isDeepSeek)
        let named = SessionRuntimeMonitor.shared.info(for: session.id)?.label
            ?? (provider == "Claude" ? ClaudeSessionSupport.title(for: model) : model)
        let project = insightProject(session)
        var entry = SessionInsightEntry(
            id: session.id.rawValue.uuidString, name: SessionDisplayName.label(for: session, titleCounts: titleCounts),
            projectID: project.id, project: project.name, provider: provider,
            status: status == .resourceUnknown && CockpitResourceComposition.shared.isStartUnknown(session.id)
                ? "resource_start_unknown" : status.insightKey, workingDirectory: session.path,
        )
        entry.statusCount = status.insightCount
        entry.statusReason = ClaudeSessionSupport.insightStatusReason(session, status: status)
        entry.model = named.isEmpty ? nil : named
        let link = CockpitWorkerLinks.shared.links[session.id]
        entry.agentMode = CockpitSessionAgentModes.shared.effectiveMode(for: session.id, link: link).insightKey
        entry.goal = SessionInsightEntry.oneLine(CockpitSessionInsight.goalText(
            task: task?.source.goal, native: session.isClaudeSession
                ? CockpitClaudeGoals.goal(for: session.id)
                : session.isAntigravitySession
                ? CockpitSessionAgentModes.shared.activeGoal(for: session.id)
                : nativeGoalObservation(for: session)?.goal?.objective,
        ))
        if session.isOpenCodeSession {
            entry.goal = CockpitSessionInsight.openCodeGoalText(CockpitNativeGoalObservation.openCodeGoal(for: session))
        }
        entry.role = insightRole(session)
        entry.workerDelegationID = link?.delegationID; entry.workerParentSessionID = link?.parent.rawValue.uuidString
        entry.process = process; entry.accountID = session.accountID.rawValue.uuidString
        entry.nativeThreadID = session.threadID; entry.workerNonGoals = link?.contract?.nonGoals
        entry.handoffAccountID = session.isClaudeSession
            ? CockpitProviderOrigins.origin(for: session.id)?.accountID.rawValue.uuidString : nil
        entry.priorBindings = Self.priorBindings(of: session.id)
        return entry
    }

    /// Chats share only a hidden container (ADR 0026).
    private func insightProject(_ session: WorkspaceSession) -> (id: String, name: String) {
        guard isChatSession(session.id) else { return (session.projectID.rawValue.uuidString, session.project) }
        let top = CockpitSessionInsight.chat(of: session.id) { id in
            CockpitWorkerLinks.shared.links[id].map(\.parent).flatMap { isChatSession($0) ? $0 : nil }
        }
        let chat = workspaceSessions.session(top) ?? session
        return ("chat-" + chat.id.rawValue.uuidString, "Chat „\(chat.session)“")
    }

    private func insightRole(_ session: WorkspaceSession) -> String? {
        var parts = [CockpitSessionRoles.shared.role(for: session.id)?.name].compactMap(\.self).filter { !$0.isEmpty }
        if let link = CockpitWorkerLinks.shared.links[session.id], !link.reported {
            let parent = workspaceSessions.session(link.parent)
                .map { SessionDisplayName.label(for: $0, among: workspaceSessions) } ?? "eine andere Session"
            parts.append("Worker für „\(parent)“ (Delegation \(link.delegationID))")
        }
        if isChat(session) {
            parts.append("Chat")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

extension SessionStatus {
    /// The stable key the helpers read; they word it for the agent themselves.
    var insightKey: String {
        switch self {
        case .working: "working"
        case .subagents: "subagents"
        case .background: "background"
        case .checking: "checking"
        case .unavailable: "unavailable"
        case .waiting: "waiting"
        case .limited: "limited"
        case .blocked: "blocked"
        case .outOfCredit: "out_of_credit"
        case .paused: "paused"
        case .ready: "ready"
        case .done: "done"
        case .stopped: "stopped"
        case .scopeStopped: "scope_stopped"
        case .sleeping: "sleeping"
        case .resourceWaiting: "resource_waiting"
        case .resourceUnknown: "resource_unknown"
        case .failed: "failed"
        }
    }

    var insightCount: Int? {
        switch self {
        case let .subagents(count), let .background(count): count
        default: nil
        }
    }
}
