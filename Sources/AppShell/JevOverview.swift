import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// Jev's page: the hero card with state and budget, the verdicts that need a look as cards, and the
/// week's history as a table by day. A selected verdict opens beside everything as "Urteil prüfen".
struct JevOverview: View {
    let jev: CockpitJev
    let openSettings: () -> Void
    let openSession: (SessionID) -> Void
    @State private var filter = JevHistoryFilter.all
    @State private var query = ""
    @State private var limit = 60
    @State private var selection: UUID?
    @State private var showsMessages = false

    var body: some View {
        let model = JevPageModel(recent: jev.recent)
        let history = model.history(filter: filter, query: query)
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 20) {
                JevStatusHeader(jev: jev, agreement: JevAgreement(records: model.records), openSettings: openSettings)
                JevAttentionStrip(records: model.attention(), select: { selection = $0 }, showAll: {
                    filter = .differs
                })
                VStack(spacing: 0) {
                    historyBar(count: history.count)
                    JevHistoryHeader()
                    Divider()
                    list(history: history)
                }
                .background(CockpitSignal.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(CockpitSignalOutline(radius: 16))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .frame(minWidth: 560)
            if let id = selection, let record = model.records.first(where: { $0.id == id }) {
                JevRecordDetail(record: record, close: { selection = nil }, open: sessionOpener(for: record))
                    .frame(width: 360)
                    .background(CockpitSignal.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(CockpitSignalOutline(radius: 16))
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(20)
        .animation(.easeInOut(duration: 0.2), value: selection)
        .onChange(of: filter) { limit = 60 }
        .onChange(of: query) { limit = 60 }
    }

    private func list(history: [DecisionRecord]) -> some View {
        List(selection: $selection) {
            if history.isEmpty {
                CockpitSignalEmptyState(
                    query.isEmpty ? String(localized: "Keine Bewertungen", bundle: .main)
                        : String(localized: "Keine Treffer", bundle: .main),
                    systemImage: "text.magnifyingglass",
                    message: query.isEmpty
                        ? String(localized: "In den letzten 7 Tagen gibt es hierzu keine Urteile.", bundle: .main)
                        : String(localized: "Suche oder Filter ändern.", bundle: .main),
                )
                .listRowSeparator(.hidden)
            }
            ForEach(JevPageModel.days(Array(history.prefix(limit)))) { day in
                Section(JevHistoryHeader.dayTitle(day.start)) {
                    ForEach(day.records) { JevRecordRow(record: $0).tag($0.id) }
                }
            }
            if history.count > limit {
                Button("Weitere \(history.count - limit) Bewertungen anzeigen") { limit += 60 }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
            messages
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
    }

    private func historyBar(count: Int) -> some View {
        HStack(spacing: 12) {
            Text("Verlauf").font(.cockpitSignal(.title3)).foregroundStyle(CockpitSignal.paper)
            Text("\(count) Urteile · 7 Tage").font(.caption).foregroundStyle(CockpitSignal.secondary)
            Spacer()
            Picker("Filter", selection: $filter) {
                ForEach(JevHistoryFilter.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden().fixedSize()
            TextField("Projekt, Aktion oder Text suchen", text: $query)
                .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                .accessibilityIdentifier("jev.search")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    @ViewBuilder
    private var messages: some View {
        if !jev.skippedRounds.isEmpty {
            Section("Meldungen (\(jev.skippedRounds.count))", isExpanded: $showsMessages) {
                ForEach(jev.skippedRounds.reversed().prefix(30)) { event in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(event.createdAt, format: .dateTime.hour().minute())
                            .font(.caption.monospacedDigit()).foregroundStyle(CockpitSignal.secondary)
                        Text(.init(event.text)).font(.callout)
                    }
                }
            }
        }
    }

    private func sessionOpener(for record: DecisionRecord) -> (() -> Void)? {
        guard let raw = record.sessionID, let uuid = UUID(uuidString: raw) else { return nil }
        return { openSession(SessionID(rawValue: uuid)) }
    }
}

extension DecisionRecord {
    /// The same verdict can stand in both sections; each row needs its own list identity.
    var attentionRowID: JevRowID {
        .attention(id)
    }

    var historyRowID: JevRowID {
        .history(id)
    }
}

/// The same verdict can stand in both sections; each row keeps its own selection identity.
enum JevRowID: Hashable {
    case attention(UUID)
    case history(UUID)

    var recordID: UUID {
        switch self {
        case let .attention(id), let .history(id): id
        }
    }
}
