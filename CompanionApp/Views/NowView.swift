import CompanionAPI
import SwiftUI

/// "Jetzt": how many wait for the user, the question in front with the others one tap away, and
/// what is running. The list is read once a pass and handed down.
struct NowView: View {
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionCommands.self) private var commands
    @Environment(CompanionRouter.self) private var router
    @Environment(ComposerState.self) private var composer
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The question in front by its identity, and the place it had: when it leaves, the question
    /// that took its place comes forward, and a new arrival never moves the card.
    @State private var frontID: String?
    @State private var frontPlace = 0
    @State private var confirmation: PendingAction?
    @State private var showsTickets = false

    /// Open project sessions and chats with something running, and the ones the user stopped, so
    /// they can go on from here. Everything else is in the dashboard.
    private var running: [CompanionSessionSnapshot] {
        sync.sortedSessions.filter { $0.isRunning && ($0.isBusy || $0.isPaused) }
    }

    var body: some View {
        let queue = commands.questionQueue()
        let front = queue.frontIndex(preferred: frontID, last: frontPlace)
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    topRow.id(NowView.top)
                    NowHeadline(queue: queue)
                    NowQuotaRow { router.showsQuota = true }
                    HourlyReportCard(dashboardURL: sync.heartbeat?.dashboardURL)
                    if let front {
                        NowQuestionPager(queue: queue, front: front) { show($0, in: queue, proxy: proxy) }
                    } else {
                        Label("Gerade braucht dich keine Session.", systemImage: "checkmark.seal.fill")
                            .font(.subheadline).foregroundStyle(Theme.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .surfaceCard()
                    }
                    if !queue.tickets.isEmpty {
                        TicketQuestionsRow(tickets: queue.tickets) { showsTickets = true }
                    }
                    quickActions
                    runningSection
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
        .background(AppBackground())
        .toolbar(.hidden, for: .navigationBar)
        .refreshable { await sync.refresh() }
        .sheet(item: $confirmation) { ConfirmationCard(action: $0).presentationDetents([.medium]) }
        .sheet(isPresented: $showsTickets) { TicketQuestionsView() }
        .sheet(isPresented: Bindable(router).showsQuota) { QuotaSheet() }
        .onChange(of: front.map { queue.here[$0].questionID }, initial: true) { _, id in frontID = id }
        .onChange(of: front, initial: true) { _, place in frontPlace = place ?? 0 }
        .sensoryFeedback(.success, trigger: queue.here.count) { old, new in new < old }
        .accessibilityIdentifier("now.screen")
    }

    static let top = "now.top"

    private func show(_ index: Int, in queue: QuestionQueue, proxy: ScrollViewProxy) {
        guard queue.here.indices.contains(index) else { return }
        withAnimation(.snappy(duration: 0.22)) {
            frontID = queue.here[index].questionID
            frontPlace = index
            proxy.scrollTo(NowView.top, anchor: .top)
        }
    }

    private var topRow: some View {
        HStack {
            ConnectionPill()
            Spacer(minLength: 8)
            Button { router.showsSettings = true } label: {
                Image(systemName: "slider.horizontal.3").font(.headline).foregroundStyle(Theme.paper)
                    .frame(width: 44, height: 44).background(Circle().fill(Theme.surface))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Einstellungen")
            .accessibilityIdentifier("now.settings")
        }
    }

    /// What the iPhone starts itself; both open the writing sheet in their mode.
    private var quickActions: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            quickAction("Ticket erfassen", symbol: "plus", identifier: "now.capture") { composer.openSheet(.capture) }
            quickAction("Aufgabe starten", symbol: "play.fill", identifier: "now.task") { composer.openSheet(.task) }
        }
    }

    private func quickAction(
        _ title: LocalizedStringKey, symbol: String, identifier: String, action: @escaping () -> Void,
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.bold)).foregroundStyle(Theme.paper)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(Capsule().fill(Theme.surface))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private var runningSection: some View {
        let busy = running.count { !$0.isPaused }
        HStack {
            Text(busy == 1 ? "1 läuft" : "\(busy) laufen").font(.signal(.title2))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            DashboardLink(title: "Dashboard öffnen")
        }
        .padding(.top, 6)
        if running.isEmpty {
            Text("Keine Session läuft.").foregroundStyle(Theme.secondary)
        }
        ForEach(running.prefix(6), id: \.sessionID) { session in
            HStack(spacing: 8) {
                Button { router.openedSessionID = session.sessionID } label: { SessionRow(session: session) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("now.session.\(session.sessionID.uuidString)")
                if sync.canSteer {
                    pauseControl(session)
                }
            }
        }
        if running.count > 6 {
            Text("+ \(running.count - 6) weitere im Dashboard")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.secondary)
                .padding(.top, 2)
        }
    }

    /// Stopping is a symbol, going on is spelled out: a stopped session is the one to notice.
    private func pauseControl(_ session: CompanionSessionSnapshot) -> some View {
        Button {
            confirmation = PendingAction(action: session.isPaused ? .resumeSession : .pauseSession, session: session)
        } label: {
            if session.isPaused {
                Label("Fortsetzen", systemImage: "play.fill").font(.subheadline.weight(.bold))
                    .foregroundStyle(Theme.onPaper).padding(.horizontal, 14).frame(minHeight: 44)
                    .background(Capsule().fill(Theme.paper))
            } else {
                Image(systemName: "pause.fill").font(.subheadline.weight(.bold)).foregroundStyle(Theme.paper)
                    .frame(width: 44, height: 44).background(Circle().fill(Theme.surface))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(session.isPaused ? "\(session.displayName) fortsetzen" : "\(session.displayName) anhalten")
        .accessibilityIdentifier("now.pause.\(session.sessionID.uuidString)")
    }
}

extension CompanionQuestion: @retroactive Identifiable {
    public var id: String {
        questionID
    }
}

/// One session in a list: who and what it does. One tap opens its state.
struct SessionRow: View {
    let session: CompanionSessionSnapshot

    var body: some View {
        HStack(spacing: 10) {
            Monogram(project: session.group, initial: session.displayName, size: 36)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.displayName + " · " + session.headline).font(.subheadline.weight(.semibold))
                    .compactLine()
                Text(session.progressLine).font(.footnote).foregroundStyle(Theme.secondary).compactLine()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 52)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

extension CompanionSessionSnapshot {
    /// What the session waits for, its status otherwise.
    var progressLine: String {
        if status == .approval {
            return String(localized: "wartet auf Freigabe")
        }
        if displayState == .waiting {
            return String(localized: "wartet auf dich")
        }
        if isPaused {
            return String(localized: "pausiert")
        }
        return statusStyle.label
    }
}
