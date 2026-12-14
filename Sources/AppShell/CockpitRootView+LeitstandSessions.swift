import BoardFeature
import CoreDomain
import Foundation
import LeitstandFeature

/// App state as rows of the web dashboard (ADR 0064): status, sessions, graph and live stream. The rows come
/// from the canvas input the native board used, without a window's search.
extension CockpitRootView {
    static func leitstandID(_ id: SessionID) -> String {
        id.rawValue.uuidString.lowercased()
    }

    static func leitstandID(_ id: ProjectID) -> String {
        id.rawValue.uuidString.lowercased()
    }

    /// Feed texts are for reading at a glance, never whole replies.
    static func leitstandText(_ text: String, limit: Int = 600) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    func leitstandSessionRows(
        _ input: CanvasGraphInput, facts: CockpitSessionPresentationFacts,
    ) -> [LeitstandSessionRow] {
        let issues = Dictionary(
            CockpitBoardOverviewSource.shared.entries.compactMap { entry in
                entry.item.binding.map { ($0.sessionID.lowercased(), entry.item.reference.text) }
            }, uniquingKeysWith: { first, _ in first },
        )
        let sessions = Dictionary(workspaceSessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return input.sessions.map { session in
            let link = input.workerLinks[session.id]
            var row = LeitstandSessionRow(
                id: Self.leitstandID(session.id), projectID: Self.leitstandID(session.projectID),
                project: session.project, title: session.title,
                role: leitstandRole(sessions[session.id], isWorker: link != nil),
                provider: session.provider.rawValue, model: session.model,
                state: Self.leitstandState(session, accepted: link?.accepted == true),
            )
            Self.fill(&row, from: session, signals: facts.signals[session.id])
            row.issue = issues[row.id]
            row.startedAt = link?.startedAt
            row.branch = link?.branch
            row.parent = link.flatMap(Self.leitstandParent)
            if let contract = link?.contract {
                row.waveMode = contract.executionMode?.rawValue
                row.ownedFilesCount = contract.ownedFiles.isEmpty ? nil : contract.ownedFiles.count
            }
            row.agentMode = CockpitSessionAgentModes.shared.effectiveMode(for: session.id, link: link).insightKey
            return row
        }
    }

    private func leitstandRole(_ session: WorkspaceSession?, isWorker: Bool) -> LeitstandSessionRole {
        guard let session else { return isWorker ? .worker : .session }
        return switch situationRole(session, isWorker: isWorker) {
        case .lead: .lead
        case .orchestrator: .orchestrator
        case .worker: .worker
        default: .session
        }
    }

    private static func fill(
        _ row: inout LeitstandSessionRow, from session: CanvasSessionInput, signals: SessionStatus.Signals?,
    ) {
        row.reasoning = session.reasoningEffort
        row.account = session.account
        row.stateSince = session.waitingSince
        row.stateLine = session.stateLine
        row.goal = session.goal.map { leitstandText($0) }
        row.goalProgress = session.goalProgress
        row.blocker = row.state == .stalled ? session.shared?.title : nil
        row.lastMessage = session.lastMessage.map { leitstandText($0) }
        row.checklist = session.checklist.map { list in
            list.items.map { .init(title: $0.title, done: $0.state == .done) }
        }
        row.subagents = signals.map(\.activeSubagents)
        row.backgroundTasks = signals.map(\.backgroundTasks)
        row.tokensUsed = session.tokensUsed.map { Int($0) }
        row.quotaRemaining = session.quotaRemaining.map { $0 / 100 }
        row.supervised = session.isSupervised
        row.processRunning = session.isProcessRunning
    }

    private static func leitstandParent(_ link: WorkerLink) -> LeitstandSessionRow.Parent? {
        let state: LeitstandSessionRow.ParentState = switch CanvasGraphBuilder.state(of: link, present: true) {
        case .adopted: .adopted
        case .reported: .reported
        case .open: .open
        default: .running
        }
        return .init(sessionID: leitstandID(link.parent), delegationID: link.delegationID, state: state)
    }

    /// What waits for the user wins over the session's own status, as on the cards of the Mac.
    static func leitstandState(_ session: CanvasSessionInput, accepted: Bool) -> LeitstandSessionState {
        if session.approval != nil {
            return .approval
        }
        if session.question != nil {
            return .question
        }
        let state = leitstandState(session.shared ?? .checking)
        return state == .check && accepted ? .done : state
    }

    static func leitstandState(_ status: SessionStatus) -> LeitstandSessionState {
        switch status {
        case .waiting: .question
        case .working, .subagents: .working
        case .background, .checking: .background
        case .limited, .outOfCredit: .limited
        case .blocked, .resourceWaiting, .resourceUnknown, .failed: .stalled
        default: leitstandRestingState(status)
        }
    }

    private static func leitstandRestingState(_ status: SessionStatus) -> LeitstandSessionState {
        switch status {
        case .paused: .paused
        case .done: .check
        case .stopped, .scopeStopped: .stopped
        case .sleeping: .sleeping
        case .unavailable: .disconnected
        default: .ready
        }
    }
}

extension CockpitRootView {
    func leitstandStatusRow(sessions: [LeitstandSessionRow], waiting: Int, doneToday: Int) -> LeitstandStatusRow {
        let mayAct = LeitstandSetting.mayAct
        var row = LeitstandStatusRow(
            launchHeld: recoveryDecisionGate.holdsAutomaticWork,
            actions: .init(enabled: mayAct, reason: mayAct ? nil : Self.leitstandReadOnly),
            counts: .init(
                waiting: waiting, working: sessions.count { [.working, .background].contains($0.state) },
                ready: sessions.count { $0.state == .ready }, toCheck: sessions.count { $0.state == .check },
                doneToday: doneToday,
            ),
        )
        // TC#421: the hourly report counts hung workers and tickets released from "In Arbeit".
        row.counts.hungWorkers = CockpitHungWorkers.current.values.count { $0 }
        row.counts.inWorkReleased = CockpitBoardIdleReleases.count(since: Date().addingTimeInterval(-3600))
        row.orchestrator = leitstandOrchestrator()
        return row
    }

    static var leitstandReadOnly: String {
        String(localized: "Am Mac ist „Leitstand darf handeln“ ausgeschaltet.", bundle: .main)
    }

    private func leitstandOrchestrator(supervised: Int? = nil) -> LeitstandOrchestrator? {
        orchestration.map { controller in
            var row = LeitstandOrchestrator(
                enabled: controller.state.settings.enabled, paused: controller.isPaused,
                mode: controller.state.settings.mode.rawValue,
            )
            row.supervised = supervised
            return row
        }
    }

    func leitstandGraphRow(_ input: CanvasGraphInput) -> LeitstandGraphRow {
        let open = Set(input.sessions.map(\.projectID))
        var row = LeitstandGraphRow(
            overlaps: input.overlaps.map {
                .init(
                    sessionIDs: [Self.leitstandID($0.first), Self.leitstandID($0.second)],
                    files: $0.files.count, sharesCheckout: $0.sharesCheckout,
                )
            },
            quietProjects: projectController.projects.filter { $0.kind == .project && !open.contains($0.id) }
                .map { .init(projectID: Self.leitstandID($0.id), project: $0.name) },
        )
        row.orchestrator = leitstandOrchestrator(supervised: input.orchestrator?.supervised.count)
        row.router = input.jev.map {
            .init(mode: Self.leitstandRouterMode($0.configuredMode), available: $0.availability == .configured)
        }
        return row
    }

    private static func leitstandRouterMode(_ mode: CanvasJevProjection.Mode) -> String {
        switch mode {
        case .off: String(localized: "aus", bundle: .main)
        case .shadow: String(localized: "Schatten", bundle: .main)
        case .live: String(localized: "live", bundle: .main)
        case .emergency: String(localized: "Notbetrieb", bundle: .main)
        }
    }

    /// Newest first, at most 100: what the canvas timeline showed plus the sessions' replies and reports.
    func leitstandEventRows(_ input: CanvasGraphInput) -> [LeitstandEventRow] {
        let projects = Dictionary(input.sessions.map { ($0.id, $0.project) }, uniquingKeysWith: { first, _ in first })
        let moves = input.events.map { Self.leitstandEventRow($0, projects: projects) }
        let scope = CanvasProjectScope(selectedProjects: [], sessionProjects: [:])
        let words = canvasHistory(scope: scope).map { entry in
            var row = LeitstandEventRow(
                id: "h:\(entry.id)", at: entry.date, kind: entry.kind == .report ? .report : .reply,
            )
            row.sessionID = entry.sessionID.uuidString.lowercased()
            row.project = entry.project
            row.text = Self.leitstandText(entry.text)
            return row
        }
        return Array((moves + words).sorted { $0.at > $1.at }.prefix(100))
    }

    private static func leitstandEventRow(_ event: CanvasEvent, projects: [SessionID: String]) -> LeitstandEventRow {
        let ends = [event.from, event.to].compactMap { node -> SessionID? in
            guard case let .session(id)? = node else { return nil }
            return id
        }
        var row = LeitstandEventRow(
            id: event.id, at: event.date, kind: LeitstandEventRowKind(rawValue: event.kind.rawValue) ?? .cockpitNote,
        )
        // The session acted upon comes last; with two sessions the first is its peer.
        row.sessionID = ends.last.map(leitstandID)
        row.peerSessionID = ends.count == 2 ? leitstandID(ends[0]) : nil
        row.project = ends.last.flatMap { projects[$0] }
        row.text = leitstandText(event.text)
        return row
    }
}
