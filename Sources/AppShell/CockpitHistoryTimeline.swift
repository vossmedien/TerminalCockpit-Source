import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// The general history (Signal README, Entscheidung 1–3; artboard `Verlauf`): key figures, filter by kind,
/// project, period and text, the rows by day and the selected row's chain. Jev's automatic decisions are a
/// kind of their own with their own chip, shown by default (user decision 21.11.2026). A reading view: no
/// coral, "Zusammenfassen" is a capsule in the summary card.
struct CockpitHistoryTimeline: View {
    /// Read here, not in the root: a refresh re-evaluates only this view.
    let store: CockpitHistoryTimelineStore
    /// `true` reads now; `false` only when the loaded history is older than the store's minimum age.
    let refresh: (_ force: Bool) async -> Void
    /// Whether a row's session is still in the workspace; only then the card offers "Session öffnen".
    let canOpenSession: (String) -> Bool
    let openSession: (String) -> Void
    /// The summary card's inputs; the card covers the sessions of the chosen project (all without one).
    let summary: CockpitHistorySummaryInputs?
    @State private var filter = ActivityTimelineFilter()
    @State private var selection: String?

    var body: some View {
        let timeline = store.timeline
        // Filtered once per evaluation; days, figures and the selection derive from these rows.
        let rows = timeline.filtered(filter)
        GeometryReader { geometry in
            let wide = geometry.size.width >= 980
            VStack(alignment: .leading, spacing: CockpitSpacing.large) {
                CockpitHistoryTimelineHeader(store: store, refresh: refresh)
                if timeline.events.isEmpty {
                    emptyHistory
                } else {
                    // Up to five fixed figure cards plus the card's minimum width need more than the list.
                    overview(rows, wide: geometry.size.width >= 1240)
                    CockpitHourlyReportCard()
                    CockpitHistoryTimelineFilterBar(filter: $filter, projects: timeline.projects)
                    content(rows, timeline: timeline, wide: wide)
                }
            }
            .padding(CockpitSpacing.xLarge)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(CockpitSignal.ink)
        // Abfrageschleife: the history has no change signal of its own; while visible it reads every 30 s,
        // and the store skips a read younger than its minimum age.
        .task {
            while !Task.isCancelled {
                await refresh(false)
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .onChange(of: filter) {
            if let selection, !store.timeline.filtered(filter).contains(where: { $0.id == selection }) {
                self.selection = nil
            }
        }
    }

    @ViewBuilder
    private var emptyHistory: some View {
        if store.loadedAt == nil {
            ProgressView("Verlauf wird gelesen …").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            CockpitSignalEmptyState(
                String(localized: "Noch kein Verlauf", bundle: .main), systemImage: "clock.arrow.circlepath",
                message: String(
                    // swiftlint:disable:next line_length
                    localized: "Hier erscheinen Aufträge, Abschlüsse, Releases und Entscheidungen, sobald Sessions arbeiten.",
                    bundle: .main,
                ),
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Key figures over the filtered rows next to the one summary card; the layout switches, the card stays
    /// the same view, so its model choice survives a resize.
    private func overview(_ rows: [ActivityTimelineEvent], wide: Bool) -> some View {
        let counts = rows.reduce(into: [ActivityTimelineKind: Int]()) { $0[$1.kind, default: 0] += 1 }
        let figures = [
            Figure(title: String(localized: "Abschlüsse", bundle: .main), value: counts[.completion] ?? 0, role: .done),
            Figure(title: String(localized: "Aufträge", bundle: .main), value: counts[.task] ?? 0, role: .info),
            Figure(title: String(localized: "Releases", bundle: .main), value: counts[.release] ?? 0, role: .release),
            Figure(
                title: String(localized: "Entscheidungen", bundle: .main),
                value: (counts[.decision] ?? 0) + (counts[.jevDecision] ?? 0), role: .decision,
            ),
        ]
        let running = rows.count { $0.kind == .task && $0.result == .pending }
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: CockpitSpacing.medium))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: CockpitSpacing.medium))
        return layout {
            figuresRow(figures, running: running)
            if let summary {
                summary.card(projects: filter.projects)
                    .frame(minWidth: wide ? 360 : nil, maxWidth: wide ? 520 : .infinity)
            }
        }
    }

    private struct Figure {
        let title: String
        let value: Int
        let role: CockpitSignal.Role
    }

    private func figuresRow(_ figures: [Figure], running: Int) -> some View {
        HStack(spacing: CockpitSpacing.medium) {
            ForEach(figures, id: \.title) { figure in
                figureCard(figure)
            }
            if running > 0 {
                figureCard(Figure(
                    title: String(localized: "Aufträge laufen", bundle: .main), value: running, role: .working,
                ))
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func figureCard(_ figure: Figure) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(figure.value, format: .number).font(.cockpitSignal(.title)).foregroundStyle(figure.role.text)
            Text(figure.title).font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
        .frame(minWidth: 96, alignment: .leading)
        .cockpitSignalCard(padding: CockpitSpacing.medium)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func content(_ rows: [ActivityTimelineEvent], timeline: ActivityTimeline, wide: Bool) -> some View {
        if rows.isEmpty {
            CockpitSignalEmptyState(
                String(localized: "Nichts im Filter", bundle: .main), systemImage: "line.3.horizontal.decrease.circle",
                message: String(
                    localized: "Keine Einträge passen zu Art, Projekt, Zeitraum oder Suche.",
                    bundle: .main,
                ),
                actionTitle: String(localized: "Filter zurücksetzen", bundle: .main),
            ) { filter = ActivityTimelineFilter() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let selected = selection.flatMap { id in rows.first { $0.id == id } }
            HStack(alignment: .top, spacing: CockpitSpacing.large) {
                CockpitHistoryTimelineList(days: CockpitHistoryTimelinePresentation.days(rows), selection: $selection)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if wide, let selected {
                    ScrollView { card(selected, timeline: timeline, compact: false) }
                        .scrollBounceBehavior(.basedOnSize).frame(width: 360)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !wide, let selected {
                    card(selected, timeline: timeline, compact: true).padding(.top, CockpitSpacing.small)
                }
            }
        }
    }

    private func card(_ event: ActivityTimelineEvent, timeline: ActivityTimeline, compact: Bool) -> some View {
        CockpitHistoryChainCard(
            event: event, chain: event.delegationIDs.first.map(timeline.chain(delegationID:)),
            openSession: event.sessionID.map(canOpenSession) == true ? openSession : nil,
            close: { selection = nil }, compact: compact,
        )
    }
}

/// Kind chips (Jev decisions one of them, on by default), project, period and text. From "Alles" a chip
/// shows only its kind, afterwards it shows or hides its kind; "Alles" shows every kind again.
struct CockpitHistoryTimelineFilterBar: View {
    @Binding var filter: ActivityTimelineFilter
    let projects: [String]
    var kinds: [ActivityTimelineKind] = ActivityTimelineKind.filterOrder
    var showsProject = true

    private var showsEverything: Bool {
        Set(kinds).isSubset(of: filter.kinds)
    }

    /// From "Alles" a chip narrows to its kind, so its help says that rather than "Ausblenden".
    private func chipHelp(_ on: Bool) -> String {
        if showsEverything {
            return String(localized: "Nur diese zeigen", bundle: .main)
        }
        return on ? String(localized: "Ausblenden", bundle: .main) : String(localized: "Einblenden", bundle: .main)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            ScrollView(.horizontal) {
                HStack(spacing: CockpitSpacing.xSmall) {
                    Button("Alles") { for kind in kinds {
                        filter.set(kind, visible: true)
                    } }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle(selected: showsEverything))
                    .accessibilityAddTraits(showsEverything ? .isSelected : [])
                    ForEach(kinds, id: \.self) { kind in
                        let on = filter.kinds.contains(kind)
                        Button {
                            if showsEverything {
                                filter.kinds = [kind]
                            } else {
                                filter.set(kind, visible: !on)
                                // The last chip off means nothing to show: back to every kind.
                                if !kinds.contains(where: filter.kinds.contains) {
                                    filter.kinds.formUnion(kinds)
                                }
                            }
                        } label: {
                            Label(
                                CockpitHistoryTimelinePresentation.filterTitle(kind),
                                systemImage: CockpitHistoryTimelinePresentation.symbol(kind),
                            )
                        }
                        .buttonStyle(CockpitSignalCapsuleButtonStyle(selected: on && !showsEverything))
                        .accessibilityValue(on ? String(localized: "sichtbar", bundle: .main)
                            : String(localized: "ausgeblendet", bundle: .main))
                        .help(chipHelp(on))
                    }
                }
            }
            .scrollIndicators(.hidden)
            HStack(spacing: CockpitSpacing.small) {
                if showsProject {
                    projectPicker
                }
                periodPicker
                searchField
            }
        }
    }

    private var projectPicker: some View {
        Picker("Projekt", selection: Binding(
            get: { filter.projects?.first ?? "" },
            set: { filter.projects = $0.isEmpty ? nil : [$0] },
        )) {
            Text("Alle Projekte").tag("")
            ForEach(projects, id: \.self) { Text($0).tag($0) }
        }
        .labelsHidden().frame(maxWidth: 220)
    }

    /// The presets; the model's `Period` is not `Hashable` (a custom interval), so the picker names them.
    enum PeriodChoice: Hashable, CaseIterable {
        case today, lastSevenDays, lastThirtyDays, all

        var period: ActivityTimelineFilter.Period {
            switch self {
            case .today: .today
            case .lastSevenDays: .lastSevenDays
            case .lastThirtyDays: .lastThirtyDays
            case .all: .all
            }
        }

        var title: String {
            switch self {
            case .today: String(localized: "Heute", bundle: .main)
            case .lastSevenDays: String(localized: "7 Tage", bundle: .main)
            case .lastThirtyDays: String(localized: "30 Tage", bundle: .main)
            case .all: String(localized: "Gesamt", bundle: .main)
            }
        }
    }

    private var periodPicker: some View {
        Picker("Zeitraum", selection: Binding(
            get: { PeriodChoice.allCases.first { $0.period == filter.period } ?? .all },
            set: { filter.period = $0.period },
        )) {
            ForEach(PeriodChoice.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .labelsHidden().frame(maxWidth: 140)
    }

    private var searchField: some View {
        HStack(spacing: CockpitSpacing.xSmall) {
            Image(systemName: "magnifyingglass").foregroundStyle(CockpitSignal.secondary)
            TextField("Im Verlauf suchen …", text: $filter.search)
                .textFieldStyle(.plain).accessibilityLabel("Im Verlauf suchen")
            if !filter.search.isEmpty {
                Button { filter.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(CockpitIconButtonStyle()).help("Suche leeren").accessibilityLabel("Suche leeren")
            }
        }
        .padding(.horizontal, CockpitSpacing.small)
        .frame(minWidth: 170, minHeight: CockpitLayout.minimumInteractiveSize)
        .background(CockpitSignal.surfaceRaised, in: .rect(cornerRadius: CockpitSignal.rowRadius))
    }
}
