import CockpitInboxFeature
import CompanionAPI
import DesignSystem
import SwiftUI

/// The session history column: the general history filtered to the chosen sessions (Signal README,
/// Entscheidung 3), with the tabs "Ereignisse | Nachrichten". Messages and the summary card keep the
/// existing authorized summary controller.
struct CockpitSessionHistoryView: View {
    enum Tab: Hashable {
        case events, messages
    }

    let items: [CockpitSessionHistoryItem]
    let sources: [CockpitSessionHistoryItem.Source]
    /// The general history; the column keeps the rows of its sessions and reads the store itself, so a
    /// refresh re-evaluates only this column.
    let store: CockpitHistoryTimelineStore
    let summary: CockpitHistorySummaryController
    let targets: [CompanionSummaryTarget]
    let defaultTarget: CompanionSummaryTarget?
    let loadTargets: () async -> Void
    /// `true` reads now; `false` leaves a history younger than the store's minimum age alone.
    let refresh: (_ force: Bool) async -> Void
    let broaden: () -> Void
    let canOpenSession: (String) -> Bool
    let openSession: (String) -> Void
    let open: (CockpitSessionHistoryItem.Source) -> Void
    @State private var project = ""
    @State private var session = ""
    @State private var search = ""
    @State private var tab = Tab.events
    @State private var selection: String?

    private var projects: [CockpitSessionHistoryItem.Source] {
        var seen = Set<String>()
        return (sources + items.map(\.source)).filter { seen.insert($0.projectKey).inserted }
            .sorted { $0.project < $1.project }
    }

    private var projectSources: [CockpitSessionHistoryItem.Source] {
        sources.filter { project.isEmpty || $0.projectKey == project }
    }

    private var selectedSources: [CockpitSessionHistoryItem.Source] {
        projectSources.filter { session.isEmpty || $0.sessionID.rawValue.uuidString == session }
    }

    private var sessionChoices: [CockpitSessionHistoryItem.Source] {
        var seen = Set<CockpitSessionHistoryItem.Source.ID>()
        return (sources + items.map(\.source)).filter {
            (project.isEmpty || $0.projectKey == project) && seen.insert($0.id).inserted
        }
    }

    private var visible: [CockpitSessionHistoryItem] {
        CockpitSessionHistoryItem.recent(items.filter {
            (project.isEmpty || $0.source.projectKey == project)
                && (session.isEmpty || $0.source.sessionID.rawValue.uuidString == session)
                && (search.isEmpty || $0.markdown.localizedCaseInsensitiveContains(search)
                    || $0.source.project.localizedCaseInsensitiveContains(search)
                    || $0.source.session.localizedCaseInsensitiveContains(search))
        })
    }

    /// The history rows of the chosen sessions; messages have their own tab. Computed once per evaluation.
    private func visibleEvents() -> [ActivityTimelineEvent] {
        let ids = Set(selectedSources.map(\.sessionID.rawValue.uuidString))
        let filter = ActivityTimelineFilter(
            kinds: Set(ActivityTimelineKind.allCases).subtracting([.message]), search: search,
        )
        let now = Date()
        return store.timeline.events.filter { event in
            event.sessionID.map(ids.contains) == true && filter.admits(event, now: now, calendar: .current)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            filters
            HStack(spacing: CockpitSpacing.small) {
                Picker("Ansicht", selection: $tab) {
                    Text("Ereignisse").tag(Tab.events)
                    Text("Nachrichten").tag(Tab.messages)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                searchField
            }
            CockpitHistorySummaryCard(
                sources: selectedSources, summary: summary, targets: targets, defaultTarget: defaultTarget,
                loadTargets: loadTargets, open: open,
            )
            HStack(spacing: CockpitSpacing.small) {
                Button("Alle Sessions im Bereich", action: broaden)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                Spacer()
                Button { Task { await refresh(true) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(CockpitIconButtonStyle())
                    .help("Erneut lesen").accessibilityLabel("Erneut lesen")
            }
            .font(.caption)
            switch tab {
            case .events: eventsTab
            case .messages: messagesTab
            }
        }
        .padding(CockpitSpacing.medium).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: sources.map(\.referenceKey)) { await refresh(false) }
        .onChange(of: project) { session = "" }
        .onChange(of: sources) { validateFilters() }
    }

    @ViewBuilder
    private var eventsTab: some View {
        let events = visibleEvents()
        if events.isEmpty {
            CockpitSignalEmptyState(
                search.isEmpty ? String(localized: "Noch keine Ereignisse", bundle: .main)
                    : String(localized: "Keine passenden Ereignisse", bundle: .main),
                systemImage: "clock.arrow.circlepath",
                message: String(
                    localized: "Hier erscheinen Aufträge, Entscheidungen und Abschlüsse dieser Sessions.",
                    bundle: .main,
                ),
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: CockpitSpacing.small) {
                CockpitHistoryTimelineList(
                    days: CockpitHistoryTimelinePresentation.days(events), selection: $selection,
                    showsProject: selectedSources.count != 1,
                )
                .frame(minHeight: 180, maxHeight: .infinity)
                if let selected = events.first(where: { $0.id == selection }) {
                    CockpitHistoryChainCard(
                        event: selected, chain: selected.delegationIDs.first.map(store.timeline.chain(delegationID:)),
                        openSession: selected.sessionID.map(canOpenSession) == true ? openSession : nil,
                        close: { selection = nil }, compact: true,
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var messagesTab: some View {
        if visible.isEmpty {
            CockpitSignalEmptyState(
                search.isEmpty ? String(localized: "Noch kein Verlauf", bundle: .main)
                    : String(localized: "Keine passenden Nachrichten", bundle: .main),
                systemImage: "text.bubble",
                message: String(
                    localized: "Hier erscheinen verfügbare Nachrichten und Berichte deiner Sessions.", bundle: .main,
                ),
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            CockpitSessionHistoryTranscript(items: visible, open: open)
                .frame(minHeight: 180, maxHeight: .infinity)
        }
    }
}

extension CockpitSessionHistoryView {
    private var filters: some View {
        HStack { projectPicker; sessionPicker }
    }

    private var projectPicker: some View {
        Picker("Projekt", selection: $project) {
            Text("Alle Projekte").tag("")
            ForEach(projects, id: \.projectKey) { Text($0.project).tag($0.projectKey) }
        }.labelsHidden().frame(maxWidth: 230)
    }

    private var sessionPicker: some View {
        Picker("Session", selection: $session) {
            Text("Alle Sessions").tag("")
            ForEach(sessionChoices) { Text($0.session).tag($0.sessionID.rawValue.uuidString) }
        }.labelsHidden().frame(maxWidth: 250)
    }

    private var searchField: some View {
        HStack(spacing: CockpitSpacing.xSmall) {
            Image(systemName: "magnifyingglass").foregroundStyle(CockpitSignal.secondary)
            TextField("Im Verlauf suchen …", text: $search)
                .textFieldStyle(.plain).accessibilityLabel("Im verfügbaren Verlauf suchen")
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(CockpitIconButtonStyle()).help("Suche leeren").accessibilityLabel("Suche leeren")
            }
        }
        .padding(.horizontal, CockpitSpacing.small)
        .frame(minWidth: 150, minHeight: CockpitLayout.minimumInteractiveSize)
        .background(CockpitSignal.surfaceRaised, in: .rect(cornerRadius: CockpitSignal.rowRadius))
    }

    private func validateFilters() {
        if !project.isEmpty, !projects.contains(where: { $0.projectKey == project }) {
            project = ""
        }
        if !session.isEmpty, !sessionChoices.contains(where: { $0.sessionID.rawValue.uuidString == session }) {
            session = ""
        }
    }
}
