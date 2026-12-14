import CoreDomain
import DesignSystem
import InstructionFeature
import OrchestrationFeature
import SwiftUI
import VoiceConversationAPI
import VoiceConversationFeature

/// The Agents page (TC#134, direction B of docs/design/agents-page): the conversation with the
/// orchestrator in the middle, the situation rail beside it. Only presentation: answers go to sessions
/// and the orchestrator over the same calls as before.
struct AgentsPage: View {
    /// Whose workers are the orchestrator's orders, and how the sessions fare.
    struct Scope {
        var supervised: Set<SessionID> = []
        var held: Set<SessionID> = []
        var status: (SessionID) -> SessionStatus? = { _ in nil }
        var isRunning: (SessionID) -> Bool = { _ in true }
    }

    struct Actions {
        var resume: () async -> Void = {}
        var openDetails: () -> Void = {}
        var switchSessions: (() -> Void)?
        var openSession: (SessionID) -> Void = { _ in }
        var openNamed: (String) -> Void = { _ in }
        var projectName: (OrchestrationTaskID) -> String = { _ in "" }
        var entryProject: (UUID) -> String? = { _ in nil }
        var contextReports: () async -> [ContextFootprintReport] = { [] }
    }

    struct Voice {
        var dictation: OrchestratorDictation?
        var targets: [VoiceConversationTarget] = []
        var execute: (@MainActor (VoiceBackendRequest) async -> VoiceBackendReply)?
    }

    let controller: OrchestrationController
    let sessions: [WorkspaceSession]
    let waiting: [AgentsWaitingItem]
    var requests: OrchestrationRequests = .none
    var scope = Scope()
    var actions = Actions()
    var voice = Voice()
    /// A fixed situation for review renders; the app derives it from the worker links.
    var fixture: AgentsSituation?
    @Environment(\.agentsPageHost) private var host
    @AppStorage("cockpit.agents.rail-visible") private var showsRail = true
    @State private var chrome = OrchestrationChatChrome()
    /// The request the user picked to answer. Only this choice moves the composer to a session: a card
    /// that merely shows up never redirects words the user is typing to the orchestrator.
    @State private var selection: String?
    /// "Später": the composer goes back to the orchestrator until another thing starts waiting.
    @State private var declined = false
    /// One draft per request, so switching between questions neither loses nor misdirects typed words.
    @State private var answers: [String: String] = [:]
    @State private var orchestratorWorkers: [String: OrchestratorWorker] = [:]
    @State private var showsEvaluation = false
    @State private var showsRailPopover = false

    var body: some View {
        let situation = fixture ?? derivedSituation
        GeometryReader { geometry in
            let inline = showsRail && geometry.size.width >= 980
            VStack(spacing: 0) {
                AgentsPageHeader(
                    controller: controller, resume: actions.resume, openDetails: actions.openDetails,
                    counts: inline ? nil : counts(situation), railShown: inline,
                    toggleRail: { toggleRail(wide: geometry.size.width >= 980) }, menu: { menu },
                )
                .cockpitPopover(isPresented: $showsRailPopover, arrowEdge: .bottom) {
                    rail(situation).frame(width: 340, height: 520)
                }
                if controller.isPaused, controller.state.settings.enabled {
                    OrchestrationPausedBand().padding(.bottom, 12)
                }
                HStack(alignment: .top, spacing: 16) {
                    chat
                    if inline {
                        rail(situation).frame(width: 340)
                    }
                }
            }
            .padding(.horizontal, 28).padding(.bottom, 22)
        }
        .background(CockpitSignal.ink)
        .task(id: refreshKey) { orchestratorWorkers = CockpitOrchestratorWorkers.all() }
        .onChange(of: waiting.map(\.id)) { old, new in
            if !Set(new).isSubset(of: old) {
                declined = false
            }
        }
        .cockpitSheet(isPresented: $showsEvaluation) {
            AgentsEvaluationSheet(
                controller: controller, sessions: sessions, projectName: actions.projectName,
                contextReports: actions.contextReports, close: { showsEvaluation = false },
            )
        }
    }

    private var selected: AgentsWaitingItem? {
        waiting.first { $0.id == selection } ?? (declined ? nil : waiting.first)
    }

    private var chat: some View {
        OrchestrationChatView(
            controller: controller, resume: actions.resume, dictation: voice.dictation,
            openSession: actions.openNamed, entryProject: actions.entryProject,
            voiceTargets: voice.targets, executeVoice: voice.execute,
            chrome: chrome, redirect: redirect, aboveComposer: AnyView(aboveComposer),
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var aboveComposer: some View {
        if let notice = controller.notice {
            Label(notice, systemImage: "info.circle").font(.callout).foregroundStyle(CockpitSignal.secondary)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12)
        }
        if let selected, let index = waiting.firstIndex(where: { $0.id == selected.id }) {
            AgentsDecisionCard(
                item: selected, position: index + 1, count: waiting.count, controller: controller,
                requests: requests, write: writesHere(selected) ? nil : { pick(selected) },
                later: { selection = nil; declined = true },
            )
            .padding(.horizontal, 12)
            .id(selected.id)
        }
    }

    /// Free text answers the picked request directly at its session, as the cards did before.
    private var redirect: OrchestrationChatRedirect? {
        guard let id = selection, let item = waiting.first(where: { $0.id == id }),
              case let .request(request) = item, OrchestrationRequestRow.takesText(request) else { return nil }
        let draft = Binding(get: { answers[id] ?? "" }, set: { answers[id] = $0.isEmpty ? nil : $0 })
        return .init(
            recipient: request.project, draft: draft, send: { requests.answer(request, $0) },
            cancel: { selection = nil },
        )
    }

    private func rail(_ situation: AgentsSituation) -> some View {
        AgentsSituationRail(
            situation: situation, waiting: waiting, selection: selected?.id, select: pick,
            openSession: actions.openSession,
        )
    }

    /// The user's own choice of what to answer: its card shows, in the direct chat, and the composer
    /// writes to its session.
    private func pick(_ item: AgentsWaitingItem) {
        selection = item.id
        declined = false
        showsRailPopover = false
        chrome.showsInternal = false
    }

    /// Whether the composer already writes to this item's session, or never could.
    private func writesHere(_ item: AgentsWaitingItem) -> Bool {
        guard case let .request(request) = item, OrchestrationRequestRow.takesText(request) else { return true }
        return selection == item.id
    }

    private func toggleRail(wide: Bool) {
        if wide {
            showsRail.toggle()
        } else {
            showsRailPopover.toggle()
        }
    }

    private func counts(_ situation: AgentsSituation) -> AgentsPageCounts {
        .init(
            blocked: situation.blocked.count, waiting: waiting.count,
            running: situation.running.count, finished: situation.finishedToday.count,
        )
    }

    private var derivedSituation: AgentsSituation {
        var inputs = AgentsSituation.Inputs()
        inputs.links = CockpitWorkerLinks.shared.links
        inputs.orchestratorWorkers = orchestratorWorkers
        inputs.supervised = scope.supervised
        inputs.sessions = sessions
        inputs.status = scope.status
        inputs.isRunning = scope.isRunning
        inputs.held = scope.held
        inputs.chat = controller.chatMessages
        return AgentsSituation(inputs)
    }

    /// The orchestrator's own worker records change with a start or a report; both move these counts.
    private var refreshKey: Int {
        var hasher = Hasher()
        hasher.combine(sessions.count)
        hasher.combine(CockpitWorkerLinks.shared.links.count)
        hasher.combine(controller.chatMessages.count)
        return hasher.finalize()
    }

    @ViewBuilder private var menu: some View {
        Toggle(String(localized: "Interne Kommunikation", bundle: .main), isOn: $chrome.showsInternal)
        Button(String(localized: "Im Verlauf suchen", bundle: .main), systemImage: "magnifyingglass") {
            chrome.showsSearch = true
        }
        if voice.execute != nil {
            Button(String(localized: "Gespräch starten", bundle: .main), systemImage: "waveform") {
                chrome.showsVoiceConversation = true
            }
        }
        Divider()
        Button(String(localized: "Auswertung: Verlauf, Verbrauch, Kontext", bundle: .main), systemImage: "chart.bar") {
            showsEvaluation = true
        }
        Button(String(localized: "Entscheidungen (Jev)", bundle: .main), systemImage: "brain.head.profile") {
            host.showsJev.wrappedValue = true
        }
        if let switchSessions = actions.switchSessions {
            Button(String(localized: "Mehrere Sessions wechseln …", bundle: .main), action: switchSessions)
        }
        Divider()
        Button(String(localized: "Alle abbrechen", bundle: .main), systemImage: "xmark") {
            Task { await controller.cancelChat() }
        }
        .disabled(!controller.isWaitingToAnswerChat && !controller.isAnsweringChat)
        Button(String(localized: "Gesamten Verlauf leeren …", bundle: .main), systemImage: "trash") {
            chrome.confirmsClearing = true
        }
        .disabled(controller.chatMessages.isEmpty)
    }
}

/// What happened and what it cost, on demand: the timeline, the usage and the context report.
struct AgentsEvaluationSheet: View {
    let controller: OrchestrationController
    let sessions: [WorkspaceSession]
    let projectName: (OrchestrationTaskID) -> String
    let contextReports: () async -> [ContextFootprintReport]
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(String(localized: "Auswertung", bundle: .main)).font(.cockpitSignal(.title3))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(String(localized: "Schließen", bundle: .main), systemImage: "xmark", action: close)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
            ScrollView {
                VStack(alignment: .leading, spacing: CockpitSpacing.xLarge) {
                    OrchestrationActivityFeed(controller: controller, projectName: projectName, project: nil)
                    OrchestrationUsageSection(controller: controller, sessions: sessions)
                    OrchestrationContextReportSection(load: contextReports)
                }
                .padding(.horizontal, 20).padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 620, idealWidth: 760, minHeight: 620)
    }
}
