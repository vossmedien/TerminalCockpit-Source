import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// Jev's recent real verdicts as the sheet behind the Agents page's counter (TC#134), laid out like the
/// artboard `Agenten` ("Entscheidungen"): a header with permissions and the stop, three figures, then one
/// row per verdict with its status ring. Full history and controls use their existing components.
struct CockpitAgentsWorkspaceDecisions: View {
    let openSession: (SessionID) -> Void
    let openSettings: () -> Void
    var close: (() -> Void)?
    private let jev = CockpitJev.shared
    @State private var selectedRecord: DecisionRecord?
    @State private var showsHistory = false

    var body: some View {
        let model = JevPageModel(recent: jev.recent)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
                header
                JevStatusHeader(
                    jev: jev, agreement: JevAgreement(records: model.records), openSettings: openSettings,
                    compact: true,
                )
                JevDecisionFigures(model: model)
            }
            .padding(CockpitSpacing.large)
            Rectangle().fill(CockpitSignal.stroke).frame(height: 1)
            if model.records.isEmpty {
                CockpitSignalEmptyState(
                    String(localized: "Keine Bewertungen", bundle: .main), systemImage: "text.magnifyingglass",
                    message: String(localized: "In den letzten 7 Tagen gibt es hierzu keine Urteile.", bundle: .main),
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.records.prefix(12)) { record in
                            Button { selectedRecord = record } label: { JevDecisionRow(record: record) }
                                .buttonStyle(CockpitRowButtonStyle())
                        }
                    }
                    .padding(CockpitSpacing.small)
                }
            }
            Rectangle().fill(CockpitSignal.stroke).frame(height: 1)
            HStack {
                Spacer()
                Button(String(localized: "Verlauf", bundle: .main), systemImage: "clock") { showsHistory = true }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .help("Jev: Verlauf, Freigaben und Notaus")
            }
            .padding(CockpitSpacing.medium)
        }
        .frame(minWidth: 440, minHeight: 600)
        .task { await jev.loadHistory(); await jev.refreshKeyStatus() }
        .cockpitSheet(item: $selectedRecord) { record in
            JevRecordDetail(record: record, close: { selectedRecord = nil }, open: sessionOpener(record))
                .frame(minWidth: 360, minHeight: 560)
        }
        .cockpitSheet(isPresented: $showsHistory) { history }
    }

    /// Title, then the capsules: permissions and the emergency stop in `actionText`, then close.
    private var header: some View {
        HStack(spacing: CockpitSpacing.small) {
            Text("Entscheidungen").font(.cockpitSignal(.title3)).foregroundStyle(CockpitSignal.paper)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: CockpitSpacing.small)
            Button("Freigaben bearbeiten …", action: openSettings)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            JevEmergencyButton(jev: jev)
            if let close {
                Button("Schließen", systemImage: "xmark", action: close).labelStyle(.iconOnly)
                    .buttonStyle(CockpitIconButtonStyle()).keyboardShortcut(.cancelAction)
                    .help("Schließen")
            }
        }
    }

    /// The week's table needs about 980 pt; a narrower sheet scrolls it sideways instead of squeezing it.
    private var history: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("Schließen", systemImage: "xmark") { showsHistory = false }
                    .labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle())
                    .keyboardShortcut(.cancelAction).help("Schließen")
            }
            .padding(CockpitSpacing.medium)
            // One instance, so filter, search and the opened verdict survive a resize.
            GeometryReader { proxy in
                ScrollView(.horizontal) {
                    overview.frame(width: max(proxy.size.width, Self.historyWidth), height: proxy.size.height)
                }
            }
        }
        .frame(minWidth: 560, minHeight: 700)
        // A macOS sheet otherwise opens at its minimum width; the page size gives the table the window's room.
        .presentationSizing(.page)
    }

    private static let historyWidth: CGFloat = 1000

    private var overview: some View {
        JevOverview(jev: jev, openSettings: {
            showsHistory = false
            openSettings()
        }, openSession: { id in
            showsHistory = false
            openSession(id)
        })
    }

    private func sessionOpener(_ record: DecisionRecord) -> (() -> Void)? {
        guard let raw = record.sessionID, let id = UUID(uuidString: raw) else { return nil }
        return {
            selectedRecord = nil
            openSession(SessionID(rawValue: id))
        }
    }
}

/// The sheet's three figures (artboard `Agenten`): verdicts today, how often Jev matched what happened,
/// and how many verdicts of the last day differ, the ones its rows raise as "bitte prüfen".
struct JevDecisionFigures: View {
    let model: JevPageModel

    var body: some View {
        let agreement = JevAgreement(records: model.records)
        HStack(spacing: CockpitSpacing.small) {
            figure(
                "\(model.records.count { Calendar.current.isDateInToday($0.at) })",
                String(localized: "heute entschieden", bundle: .main), color: CockpitSignal.paper,
            )
            figure(
                agreement.rate.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "–",
                String(localized: "wie du entschieden", bundle: .main), color: CockpitSignal.doneText,
            )
            figure(
                "\(model.attention().count { JevComparison($0) == .differs })",
                String(localized: "bitte prüfen", bundle: .main),
                color: CockpitSignal.review,
            )
        }
    }

    private func figure(_ value: String, _ title: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: value).font(.cockpitSignal(.title2)).monospacedDigit().foregroundStyle(color)
            Text(verbatim: title).font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
        }
        .padding(CockpitSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CockpitSignal.surfaceRaised, in: RoundedRectangle(cornerRadius: CockpitRadius.tile))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(title): \(value)"))
    }
}

/// One verdict in the sheet: status ring, "project: verdict", where and how it compared, and the time.
/// A verdict that differs from what happened sits on a raised row, like the board's "bitte prüfen".
struct JevDecisionRow: View {
    let record: DecisionRecord

    var body: some View {
        let comparison = JevComparison(record)
        HStack(spacing: 10) {
            CockpitSignalRoleMark(JevComparisonBadge.role(comparison))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(record.project): \(CockpitJev.verdictTitle(record.verdict))")
                    .font(.body.weight(.semibold)).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                Text(verbatim: [
                    CockpitJev.siteTitle(record.site), JevComparisonBadge.title(comparison),
                    JevModeTag.title(record.mode),
                ].joined(separator: " · "))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
            }
            Spacer(minLength: CockpitSpacing.small)
            Text(record.at, format: .dateTime.hour().minute())
                .font(.caption.monospacedDigit()).foregroundStyle(CockpitSignal.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            comparison == .differs ? CockpitSignal.surfaceRaised : .clear,
            in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius),
        )
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}
