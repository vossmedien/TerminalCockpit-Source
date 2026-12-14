import CockpitInboxFeature
import CoreDomain
import DesignSystem
import InstructionFeature
import OrchestrationFeature
import SwiftUI
import VoiceConversationAPI
import VoiceConversationFeature

/// Workspace view of the orchestrator: a fixed header, then what needs the user, what runs, what
/// is done and what happened; the chat with the orchestrator sits in a trailing inspector.
struct OrchestrationDashboard: View {
    let controller: OrchestrationController
    let sessions: [WorkspaceSession]
    var embedded = false
    let openDetails: () -> Void
    let resume: () async -> Void
    let openSession: (SessionID) -> Void
    let switchAccount: (SessionID) -> Void
    var switchSessions: (() -> Void)?
    var liveStatus: (SessionID) -> SessionStatus? = { _ in nil }
    var contextReports: () async -> [ContextFootprintReport] = { [] }
    /// The canonical question center, including orchestrator questions and terminal input.
    var requests: OrchestrationRequests = .none
    var dictation: OrchestratorDictation?
    var executeVoice: (@MainActor (VoiceBackendRequest) async -> VoiceBackendReply)?
    /// Sessions a spoken turn can go to; a stopped one would only refuse it.
    var isRunning: (SessionID) -> Bool = { _ in true }
    @AppStorage("cockpit.orchestration.chat-visible") var showsChat = true
    @State var filter = OrchestrationOverviewFilter.all
    @State var project: String?
    @State var boardWidth: CGFloat = 0

    var body: some View {
        // The projection spans every workspace tile, so one body evaluates it exactly once.
        let state = boardState
        Group {
            if embedded {
                embeddedContent(state)
            } else {
                standaloneContent(state).background(CockpitColors.window)
            }
        }
        .environment(\.orchestrationOpenSession, OrchestrationSessionOpener(open: open(named:)))
    }

    private func standaloneContent(_ state: OrchestrationDashboardState) -> some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                header(state)
                    .padding(.horizontal, CockpitSpacing.xLarge)
                    .padding(.top, WorkspaceGridLayout.toolbarClearance + CockpitSpacing.small)
                    .padding(.bottom, CockpitSpacing.medium)
                Divider()
                ScrollView {
                    content(state)
                        .padding(CockpitSpacing.xLarge)
                        .frame(maxWidth: 1400, alignment: .leading)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(minWidth: 560)
            if showsChat {
                Divider()
                chat.frame(width: 400).padding(.top, WorkspaceGridLayout.toolbarClearance)
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showsChat)
        .navigationTitle(String(localized: "Orchestrierung", bundle: .main))
    }

    func header(_: OrchestrationDashboardState) -> some View {
        OrchestrationHeader(
            controller: controller,
            resume: resume, openDetails: openDetails, switchSessions: switchSessions, showsChat: $showsChat,
        )
    }

    private func content(_ state: OrchestrationDashboardState) -> some View {
        let attention = filteredRequests.count + state.proposals.count
        return VStack(alignment: .leading, spacing: CockpitSpacing.xLarge) {
            if let notice = controller.notice {
                Label(notice, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            OrchestrationKPIRow(
                filter: $filter, attention: attention, running: state.running.count,
                finished: state.finished.count, tokens: controller.state.tokensUsed ?? 0,
            )
            OrchestrationFilterBar(filter: $filter, project: $project, projects: projectNames)
            board(state)
            if filter == .all {
                OrchestrationActivityFeed(controller: controller, projectName: projectName(for:), project: project)
                OrchestrationUsageSection(controller: controller, sessions: sessions)
                OrchestrationContextReportSection(load: contextReports)
            }
        }
    }

    private func open(named name: String) {
        if let session = OrchestrationSessionLookup.session(named: name, in: sessions) {
            openSession(session.id)
        }
    }

    var chat: some View {
        OrchestrationChatView(
            controller: controller, resume: resume, dictation: dictation,
            openSession: open(named:),
            entryProject: { id in
                controller.state.journal.first { $0.actionID == id }.map { projectName(for: $0.taskID) }
            },
            hide: { showsChat = false },
            voiceTargets: sessions.filter { isRunning($0.id) }.map {
                .init(id: $0.id.rawValue, name: "\($0.project) · \($0.session)")
            },
            executeVoice: executeVoice,
        )
    }

    func row(for task: OrchestrationTask, status: SessionStatus? = nil) -> OrchestrationProjectCard {
        let shared = status ?? task.responsibleSession.flatMap { liveStatus($0.sessionID) }
        return OrchestrationProjectCard(
            task: task,
            projectName: projectName(for: task.id),
            lastDecision: controller.state.journal.last { $0.taskID == task.id },
            accountName: session(for: task)?.account,
            open: task.responsibleSession.map { identity in { openSession(identity.sessionID) } },
            switchAccount: task.responsibleSession.map { identity in { switchAccount(identity.sessionID) } },
            nativeGoalStatus: task.responsibleSession.flatMap { controller.nativeGoalStatuses[$0.sessionID] },
            resumeGoal: task.responsibleSession.map { identity in
                { Task { await controller.resumeNativeGoal(sessionID: identity.sessionID) } }
            },
            isQuotaPaused: task.responsibleSession
                .map { controller.quotaPausedSessionIDs.contains($0.sessionID) } ?? false,
            liveStatus: shared,
            // The live shared state decides the displayed word. Stored judgements are details.
            judgedStatus: shared == nil
                ? controller.currentStatus(of: task, userTurnAt: task.latestUserTurn) : .unknown,
            workers: task.responsibleSession.map {
                OrchestrationWorker.workers(
                    of: $0.sessionID,
                    links: CockpitWorkerLinks.shared.links,
                    sessions: sessions,
                )
            } ?? [],
        )
    }

    var filteredRequests: [CockpitQuestion] {
        let known = Set(sessions.map(\.id))
        return requests.questions.filter { question in
            known.contains(question.sessionID) && isRunning(question.sessionID)
                && (project == nil || question.project == project)
        }
    }

    private var projectNames: [String] {
        Set(sessions.filter { isRunning($0.id) }.map(\.project))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func session(for task: OrchestrationTask) -> WorkspaceSession? {
        task.responsibleSession.flatMap { identity in sessions.first { $0.id == identity.sessionID } }
    }

    func projectName(for taskID: OrchestrationTaskID) -> String {
        guard let sessionID = controller.state.tasks.first(where: { $0.id == taskID })?.responsibleSession?.sessionID,
              let session = sessions.first(where: { $0.id == sessionID })
        else { return String(localized: "Unbekanntes Projekt", bundle: .main) }
        return session.project
    }
}

/// Questions and approvals from the question center, with how to answer and open them.
struct OrchestrationRequests {
    let questions: [CockpitQuestion]
    let answer: (CockpitQuestion, String) -> Void
    let open: (CockpitQuestion) -> Void
    var choose: (CockpitQuestion, TerminalChoice) -> Bool = { _, _ in false }

    static var none: Self {
        Self(questions: [], answer: { _, _ in }, open: { _ in })
    }
}
