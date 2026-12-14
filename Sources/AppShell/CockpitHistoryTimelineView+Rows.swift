import CockpitInboxFeature
import DesignSystem
import Foundation
import SwiftUI

/// Words, roles and grouping of history rows, shared by the history view and the session history column.
enum CockpitHistoryTimelinePresentation {
    struct Day: Identifiable, Equatable {
        let day: Date
        let events: [ActivityTimelineEvent]

        var id: Date {
            day
        }
    }

    /// Newest day first, rows inside a day newest first (the timeline's order is kept).
    static func days(_ events: [ActivityTimelineEvent], calendar: Calendar = .current) -> [Day] {
        let grouped = Dictionary(grouping: events) { calendar.startOfDay(for: $0.at) }
        return grouped.keys.sorted(by: >).map { Day(day: $0, events: grouped[$0] ?? []) }
    }

    /// The board's colour roles: a task is a hint, a completion is done (an aborted one an error), a
    /// delivered release is filled, decisions stay plain and messages muted.
    static func role(_ event: ActivityTimelineEvent) -> CockpitSignal.Role {
        switch event.kind {
        case .task: event.result == .pending ? .working : .info
        case .decision: event.result == .changesRequested ? .review : .decision
        case .jevDecision: .decision
        case .completion: event.result == .aborted ? .error : event.result == .partial ? .review : .done
        case .release: event.result == .rejected ? .error : event.result == .delivered ? .release : .working
        case .message: .muted
        }
    }

    static func symbol(_ kind: ActivityTimelineKind) -> String {
        switch kind {
        case .task: "paperplane"
        case .decision: "checkmark.seal"
        case .jevDecision: "brain"
        case .completion: "flag.checkered"
        case .release: "shippingbox"
        case .message: "text.bubble"
        }
    }

    /// The kind's word in the filter and on the row; P1a keeps the web history's German words.
    static func kindTitle(_ kind: ActivityTimelineKind) -> String {
        switch kind {
        case .task: String(localized: "Auftrag", bundle: .main)
        case .decision: String(localized: "Entscheidung", bundle: .main)
        case .jevDecision: String(localized: "Entscheidung · Jev", bundle: .main)
        case .completion: String(localized: "Abschluss", bundle: .main)
        case .release: String(localized: "Release", bundle: .main)
        case .message: String(localized: "Nachricht", bundle: .main)
        }
    }

    /// The filter chips' plural words.
    static func filterTitle(_ kind: ActivityTimelineKind) -> String {
        switch kind {
        case .task: String(localized: "Aufträge", bundle: .main)
        case .decision: String(localized: "Entscheidungen", bundle: .main)
        case .jevDecision: String(localized: "Entscheidung · Jev", bundle: .main)
        case .completion: String(localized: "Abschlüsse", bundle: .main)
        case .release: String(localized: "Releases", bundle: .main)
        case .message: String(localized: "Nachrichten", bundle: .main)
        }
    }

    static func resultTitle(_ result: ActivityTimelineResult?) -> String? {
        switch result {
        case .none: nil
        case .success: String(localized: "erfolg", bundle: .main)
        case .partial: String(localized: "teilweise", bundle: .main)
        case .aborted: String(localized: "abgebrochen", bundle: .main)
        case .accepted: String(localized: "abgenommen", bundle: .main)
        case .changesRequested: String(localized: "Korrektur verlangt", bundle: .main)
        case .held: String(localized: "Lieferung zurückgehalten", bundle: .main)
        case .pending: String(localized: "läuft", bundle: .main)
        case .delivered: String(localized: "geliefert", bundle: .main)
        case .rejected: String(localized: "verworfen", bundle: .main)
        }
    }

    /// "Heute · Do., 20. November", "Gestern · …" or the date alone.
    static func dayTitle(_ day: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let date = day.formatted(.dateTime.weekday(.abbreviated).day().month(.wide))
        if calendar.isDate(day, inSameDayAs: now) {
            return String(localized: "Heute · \(date)", bundle: .main)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(
            day,
            inSameDayAs: yesterday,
        ) {
            return String(localized: "Gestern · \(date)", bundle: .main)
        }
        return date
    }

    static func shortDelegation(_ id: String) -> String {
        String(id.prefix(8))
    }
}

/// The rows of a filtered history by day; selecting a row shows its chain.
struct CockpitHistoryTimelineList: View {
    let days: [CockpitHistoryTimelinePresentation.Day]
    @Binding var selection: String?
    var showsProject = true

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: CockpitSpacing.xSmall, pinnedViews: [.sectionHeaders]) {
                ForEach(days) { day in
                    Section {
                        ForEach(day.events) { event in
                            CockpitHistoryTimelineRow(
                                event: event, selected: selection == event.id, showsProject: showsProject,
                            ) { selection = selection == event.id ? nil : event.id }
                        }
                    } header: {
                        Text(CockpitHistoryTimelinePresentation.dayTitle(day.day).uppercased())
                            .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, CockpitSpacing.xSmall).background(CockpitSignal.ink)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            }
            .padding(.horizontal, CockpitSpacing.small)
        }
        .cockpitSignalScrollers()
    }
}

struct CockpitHistoryTimelineRow: View {
    let event: ActivityTimelineEvent
    let selected: Bool
    let showsProject: Bool
    let select: () -> Void

    private var role: CockpitSignal.Role {
        CockpitHistoryTimelinePresentation.role(event)
    }

    private var kindLine: String {
        let kind = CockpitHistoryTimelinePresentation.kindTitle(event.kind)
        guard let result = CockpitHistoryTimelinePresentation.resultTitle(event.result) else { return kind }
        return kind + " · " + result
    }

    var body: some View {
        Button(action: select) {
            HStack(alignment: .top, spacing: CockpitSpacing.medium) {
                Text(event.at.formatted(date: .omitted, time: .shortened))
                    .font(.callout.monospacedDigit()).foregroundStyle(CockpitSignal.secondary)
                    .frame(width: 48, alignment: .leading)
                if showsProject {
                    CockpitMonogram(project: event.project, size: 24)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: CockpitSpacing.xSmall) {
                        CockpitSignalRoleMark(role, size: 10)
                        Text(kindLine).font(.caption.weight(.semibold)).foregroundStyle(role.text)
                    }
                    Text(showsProject ? event.project + " · " + event.title : event.title)
                        .font(.body.weight(.medium)).foregroundStyle(CockpitSignal.paper).lineLimit(2)
                    if let detail = event.detail, !detail.isEmpty {
                        Text(detail).font(.callout).foregroundStyle(CockpitSignal.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                if let delegation = event.delegationIDs.first {
                    Text(String(
                        localized: "Auftrag \(CockpitHistoryTimelinePresentation.shortDelegation(delegation))",
                        bundle: .main,
                    ))
                    .font(.caption.monospaced()).foregroundStyle(CockpitSignal.secondary)
                }
            }
            .padding(CockpitSpacing.small)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(CockpitRowButtonStyle())
        .cockpitSignalSelection(selected)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            event.at.formatted(date: .omitted, time: .shortened) + ", " + role.accessibilityLabel(for: kindLine)
                + ", " + event.project + ", " + event.title,
        )
        .accessibilityValue(event.detail ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The selected row in full with its delegation's chain task → decision → completion → release. `compact`
/// (narrow window, session column) caps the detail text so the card stays below the list.
struct CockpitHistoryChainCard: View {
    let event: ActivityTimelineEvent
    let chain: ActivityTimelineChain?
    let openSession: ((String) -> Void)?
    let close: () -> Void
    var compact = false

    var body: some View {
        if compact {
            // Natural height while it fits, otherwise a bounded scroller: the list above keeps its room.
            ViewThatFits(in: .vertical) {
                card
                ScrollView { card }.scrollBounceBehavior(.basedOnSize).cockpitSignalScrollers()
            }
            .frame(maxHeight: 260)
        } else {
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            HStack {
                Text(header.uppercased()).font(.caption.weight(.semibold))
                    .foregroundStyle(CockpitHistoryTimelinePresentation.role(event).text)
                Spacer()
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(CockpitIconButtonStyle())
                    .help(String(localized: "Details schließen", bundle: .main))
                    .accessibilityLabel(String(localized: "Details schließen", bundle: .main))
            }
            Text(event.title).font(.cockpitSignal(.title3)).foregroundStyle(CockpitSignal.paper)
                .lineLimit(compact ? 2 : nil).textSelection(.enabled)
            if let detail = event.detail, !detail.isEmpty {
                Text(detail).font(.callout).foregroundStyle(CockpitSignal.secondary)
                    .lineLimit(compact ? 3 : nil).textSelection(.enabled)
            }
            if let chain {
                VStack(alignment: .leading, spacing: CockpitSpacing.small) {
                    Text("Kette · Auftrag \(CockpitHistoryTimelinePresentation.shortDelegation(chain.delegationID))")
                        .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
                    ForEach(chain.steps) { step in
                        chainStep(step)
                    }
                }
                .padding(CockpitSpacing.medium)
                .background(CockpitSignal.surfaceRaised, in: .rect(cornerRadius: CockpitSignal.rowRadius))
            }
            LabeledContent(String(localized: "Projekt", bundle: .main), value: event.project)
                .font(.callout)
            if let sessionID = event.sessionID, let openSession {
                Button(String(localized: "Session öffnen", bundle: .main)) { openSession(sessionID) }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cockpitSignalCard()
    }

    private var header: String {
        let kind = CockpitHistoryTimelinePresentation.kindTitle(event.kind)
        guard let result = CockpitHistoryTimelinePresentation.resultTitle(event.result) else { return kind }
        return kind + " · " + result
    }

    private func chainStep(_ step: ActivityTimelineChain.Step) -> some View {
        let last = step.events.last
        let role: CockpitSignal.Role = last.map(CockpitHistoryTimelinePresentation.role) ?? .muted
        let value: String = if let last {
            last.at.formatted(date: .abbreviated, time: .shortened)
                + (CockpitHistoryTimelinePresentation.resultTitle(last.result).map { " · " + $0 } ?? "")
        } else {
            String(localized: "noch offen", bundle: .main)
        }
        return HStack(spacing: CockpitSpacing.small) {
            CockpitSignalRoleMark(role, size: 10)
            Text(CockpitHistoryTimelinePresentation.kindTitle(step.kind)).font(.callout.weight(.medium))
                .foregroundStyle(step.isReached ? CockpitSignal.paper : CockpitSignal.secondary)
            Spacer(minLength: CockpitSpacing.small)
            Text(value).font(.callout).foregroundStyle(CockpitSignal.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
