import AppKit
import AutomationDomain
import DesignSystem
import SwiftUI

/// Top status bar of the inbox: how many decisions wait for the user and whether the list sorts by impact.
struct InboxWaitingHeader: View {
    let waiting: Int
    let showsImpactSort: Bool

    var body: some View {
        HStack(spacing: CockpitSpacing.small) {
            Circle()
                .fill(waiting > 0 ? CockpitSignal.action : CockpitSignal.secondary)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(String(localized: "\(waiting) warten auf dich", bundle: .main))
                .font(.cockpitSignal(.callout, .heavy))
                .monospacedDigit()
                .foregroundStyle(CockpitSignal.paper)
            Spacer(minLength: CockpitSpacing.small)
            if showsImpactSort {
                Text(String(localized: "Sortiert nach Blockadewirkung", bundle: .main))
                    .font(.caption)
                    .foregroundStyle(CockpitSignal.secondary)
            }
        }
        .padding(.horizontal, CockpitSpacing.large)
        .padding(.top, CockpitSpacing.medium)
        .padding(.bottom, CockpitSpacing.xSmall)
        .accessibilityElement(children: .combine)
    }
}

/// Filter capsules, search and refresh above the inbox list (board `Automatik`): the four everyday
/// views as capsules, the rarer ones behind one "Filter" menu that shows the chosen one.
struct InboxFilterBar: View {
    static let primaryFilters: [InboxQuery.Filter] = [.decisions, .attention, .unread, .all]

    @Binding var filter: InboxQuery.Filter
    @Binding var search: String
    let isUpdating: Bool
    let refresh: () -> Void

    var body: some View {
        HStack(spacing: CockpitSpacing.small - 2) {
            ForEach(Self.primaryFilters, id: \.self) { option in
                Button(option.title) { filter = option }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle(selected: filter == option))
                    .accessibilityAddTraits(filter == option ? [.isSelected] : [])
            }
            moreFilters
            Spacer(minLength: CockpitSpacing.small)
            TextField(String(localized: "Mitteilungen durchsuchen", bundle: .main), text: $search)
                .textFieldStyle(.plain)
                .padding(.horizontal, CockpitSpacing.medium)
                .frame(maxWidth: 260, minHeight: CockpitLayout.minimumInteractiveSize)
                .background(Capsule().fill(CockpitSignal.surfaceRaised))
            Button(action: refresh) { Image(systemName: "arrow.clockwise") }
                .buttonStyle(CockpitIconButtonStyle())
                .help(String(localized: "Aktualisieren", bundle: .main))
                .accessibilityLabel(String(localized: "Aktualisieren", bundle: .main))
        }
        .disabled(isUpdating)
        .padding(.horizontal, CockpitSpacing.large)
        .padding(.vertical, CockpitSpacing.medium)
    }

    private var moreFilters: some View {
        let isSecondary = !Self.primaryFilters.contains(filter)
        return Menu {
            ForEach(InboxQuery.Filter.allCases.filter { !Self.primaryFilters.contains($0) }, id: \.self) { option in
                Button(option.title) { filter = option }
            }
        } label: {
            Text(isSecondary ? filter.title : String(localized: "Filter", bundle: .main))
        }
        .menuStyle(.button)
        .buttonStyle(CockpitSignalCapsuleButtonStyle(selected: isSecondary))
        .fixedSize()
    }
}

/// One inbox line: kind in its Signal role, title, short number `Q<n>`, impact chip, source, headline;
/// unread as a dot (coral when the line is a failure or waits for you).
struct InboxRow: View {
    let item: InboxItem
    let source: String
    var shortID: String?
    var blockedCount = 0

    var body: some View {
        let content = InboxMessageContent(event: item.event)
        let role = item.event.signalRole
        HStack(alignment: .top, spacing: CockpitSpacing.small + 2) {
            Image(systemName: item.event.kind.symbol).foregroundStyle(role.text).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: CockpitSpacing.small) {
                    Text(item.event.title).fontWeight(item.isUnread ? .semibold : .regular).lineLimit(2)
                        .foregroundStyle(CockpitSignal.paper)
                    Spacer(minLength: 4)
                    if let shortID {
                        InboxShortIDText(shortID: shortID)
                    }
                    if let impact = InboxDecisionOverlay.impactLabel(for: blockedCount) {
                        Text(verbatim: impact)
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(CockpitSignal.actionText)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(CockpitSignal.surfaceRaised))
                            .overlay(Capsule().strokeBorder(CockpitSignal.stroke))
                            .help(String(
                                localized: "Anzahl offener Aufträge und Tickets an dieser Frage",
                                bundle: .main,
                            ))
                    }
                }
                Text(verbatim: source).font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(2)
                Text(verbatim: content.headline).font(.callout).foregroundStyle(CockpitSignal.secondary).lineLimit(2)
                Text(verbatim: content.status).font(.caption.weight(.semibold)).foregroundStyle(role.text)
            }
            if let count = item.disposition.groupedCount, count > 1 {
                Text(verbatim: "×\(count)").font(.caption.monospacedDigit()).foregroundStyle(CockpitSignal.secondary)
                    .help(String(localized: "Gleiche Fehler dieser Session, gebündelt", bundle: .main))
            }
            if item.isUnread {
                Circle().fill(role == .error || role == .yourTurn ? CockpitSignal.actionText : CockpitSignal.paper)
                    .frame(width: 8, height: 8).padding(.top, 5)
                    .accessibilityLabel(String(localized: "Ungelesen", bundle: .main))
            }
        }
        .padding(.vertical, 4)
    }
}

/// A decision's short number `Q<n>` in tabular digits, spoken as „Rückfrage Q<n>“ and copied from its
/// context menu. Not selectable: `.textSelection` turns the text into a platform view on macOS, and an
/// explicit label on it recursed without end in SwiftUI's label override until the main thread's stack
/// overflowed whenever the accessibility tree was read (TC#397, `docs/qa/ax-crash-1211/README.md`).
public struct InboxShortIDText: View {
    let shortID: String

    public init(shortID: String) {
        self.shortID = shortID
    }

    public var body: some View {
        Text(verbatim: shortID)
            .font(.caption.monospaced().monospacedDigit().weight(.semibold))
            .foregroundStyle(CockpitSignal.secondary)
            .help(String(localized: "Kurznummer für Antworten per Nummer, etwa „\(shortID) ja“", bundle: .main))
            .accessibilityLabel(String(localized: "Rückfrage \(shortID)", bundle: .main))
            .contextMenu {
                Button(String(localized: "Kopieren", bundle: .main)) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(shortID, forType: .string)
                }
            }
    }
}

extension InboxEvent {
    /// The Signal role of a line: failures in error, open questions as "your turn", results as done.
    var signalRole: CockpitSignal.Role {
        switch (kind, status) {
        case (_, .failed), (.failure, _): .error
        case (.question, .waiting), (.decision, .waiting): .yourTurn
        case (.question, _), (.decision, _): .decision
        case (.result, _), (_, .resolved): .done
        case (_, .working), (.recovery, _): .working
        case (.schedule, _), (.mail, _): .info
        case (.summary, _): .neutral
        }
    }
}
