import CoreDomain
import DesignSystem
import SwiftUI

/// The rail of the Agents page (TC#134): what waits for the user, what runs and what finished today,
/// each with its real count; "Blockiert" stands on top only while something is stuck.
struct AgentsSituationRail: View {
    let situation: AgentsSituation
    let waiting: [AgentsWaitingItem]
    let selection: String?
    let select: (AgentsWaitingItem) -> Void
    let openSession: (SessionID) -> Void
    @State private var expanded = Set<String>()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if !situation.blocked.isEmpty {
                        section(
                            String(localized: "Blockiert", bundle: .main), count: situation.blocked.count,
                            urgent: true, items: situation.blocked, tint: CockpitSignal.action, empty: "",
                        )
                        divider
                    }
                    waitingSection
                    divider
                    section(
                        String(localized: "Läuft", bundle: .main), count: situation.running.count,
                        items: situation.running, tint: CockpitSignal.working,
                        empty: String(localized: "Kein Worker läuft.", bundle: .main),
                    )
                    divider
                    section(
                        String(localized: "Fertig heute", bundle: .main), count: situation.finishedToday.count,
                        items: situation.finishedToday, tint: CockpitSignal.done,
                        empty: String(localized: "Heute noch nichts abgeschlossen.", bundle: .main),
                    )
                }
                .padding(.horizontal, 8).padding(.vertical, 14)
            }
            AgentsRailFooter()
        }
        .modifier(CockpitSignalCard(padding: 0))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Lage", bundle: .main))
    }

    private var divider: some View {
        Rectangle().fill(CockpitSignal.stroke).frame(height: 1).padding(.horizontal, 12).padding(.vertical, 6)
    }

    @ViewBuilder private var waitingSection: some View {
        let title = String(localized: "Wartet auf dich", bundle: .main)
        header(title, count: waiting.count, urgent: !waiting.isEmpty)
        if waiting.isEmpty {
            emptyLine(String(localized: "Nichts wartet auf dich.", bundle: .main))
        }
        ForEach(shown(waiting, in: title)) { item in
            Button { select(item) } label: {
                row(
                    project: item.project, meta: [item.kind.title, item.date.map(Self.relative)].compactMap(\.self),
                    detail: item.preview, dot: nil, selected: item.id == selection,
                )
            }
            .buttonStyle(CockpitRowButtonStyle(showsHover: item.id != selection))
            .accessibilityAddTraits(item.id == selection ? .isSelected : [])
        }
        more(waiting.count, in: title)
    }

    @ViewBuilder
    private func section(
        _ title: String, count: Int, urgent: Bool = false, items: [AgentsSituation.Item], tint: Color, empty: String,
    ) -> some View {
        header(title, count: count, urgent: urgent)
        if items.isEmpty {
            emptyLine(empty)
        }
        ForEach(shown(items, in: title)) { item in
            let content = row(
                project: item.project, meta: [item.date.map(Self.relative)].compactMap(\.self),
                detail: [item.title, item.reason].compactMap(\.self).joined(separator: " · "),
                dot: item.isActive ? tint : CockpitSignal.secondary, selected: false,
            )
            if let session = item.sessionID {
                Button { openSession(session) } label: { content }
                    .buttonStyle(CockpitRowButtonStyle()).help(String(localized: "Session öffnen", bundle: .main))
            } else {
                content
            }
        }
        more(items.count, in: title)
    }

    private func header(_ title: String, count: Int, urgent: Bool) -> some View {
        HStack(spacing: 8) {
            Text(title.uppercased()).font(.system(size: 11, weight: .bold)).tracking(0.6)
                .foregroundStyle(urgent && count > 0 ? CockpitSignal.actionText : CockpitSignal.secondary)
            Spacer(minLength: 8)
            AgentsCountBadge(count: count, urgent: urgent)
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func emptyLine(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(CockpitSignal.secondary)
            .padding(.horizontal, 12).padding(.bottom, 6)
    }

    private func row(project: String, meta: [String], detail: String, dot: Color?, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                if let dot {
                    Circle().fill(dot).frame(width: 8, height: 8).accessibilityHidden(true)
                }
                Text(project).font(.callout.weight(.semibold)).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                Text(meta.joined(separator: " · ")).font(.caption).foregroundStyle(CockpitSignal.secondary)
                    .lineLimit(1).layoutPriority(-1)
            }
            if !detail.isEmpty {
                Text(detail).font(.callout).foregroundStyle(CockpitSignal.secondary)
                    .lineLimit(2).multilineTextAlignment(.leading)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: CockpitLayout.minimumInteractiveSize, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(selected ? CockpitSignal.surfaceRaised : .clear)
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(selected ? CockpitSignal.action : .clear)
                }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private func shown<Item>(_ items: [Item], in section: String) -> [Item] {
        expanded.contains(section) ? items : Array(items.prefix(Self.sectionLimit))
    }

    @ViewBuilder
    private func more(_ count: Int, in section: String) -> some View {
        if count > Self.sectionLimit {
            Button(expanded.contains(section)
                ? String(localized: "Weniger zeigen", bundle: .main)
                : String(localized: "Alle \(count) zeigen", bundle: .main)) {
                    expanded.formSymmetricDifference([section])
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .padding(.horizontal, 12)
        }
    }

    private static let sectionLimit = 6

    private static func relative(_ date: Date) -> String {
        date.formatted(.relative(presentation: .named))
    }
}

/// A count as the rail and the collapsed header show it; coral once something needs the user.
struct AgentsCountBadge: View {
    let count: Int
    var urgent = false

    var body: some View {
        let hot = urgent && count >= 1
        Text(count, format: .number)
            .font(.system(size: 15, weight: .black, design: .rounded)).monospacedDigit()
            .foregroundStyle(hot ? CockpitSignal.onColor : count < 1 ? CockpitSignal.secondary : CockpitSignal.paper)
            .padding(.horizontal, 7).frame(minWidth: 24, minHeight: 24)
            .background(hot ? CockpitSignal.action : CockpitSignal.surfaceRaised, in: Capsule())
    }
}

/// The rail's last line: a model window that holds routing, and Jev's verdicts of today as the way into
/// its history (TC#134: Jev is a counter here, not a column).
private struct AgentsRailFooter: View {
    @Environment(\.agentsPageHost) private var host
    private let bridge = CockpitUsageBridge.shared
    private let jev = CockpitJev.shared
    @State private var verdictsToday = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let window {
                Text(window).font(.caption.monospacedDigit()).foregroundStyle(CockpitSignal.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(String(localized: "Modellfenster im Routing", bundle: .main))
            }
            Button { host.showsJev.wrappedValue = true } label: {
                Text(String(localized: "Entscheidungen von Jev: \(verdictsToday) heute", bundle: .main))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
                    .padding(.horizontal, 6).frame(minHeight: CockpitLayout.minimumInteractiveSize)
            }
            .buttonStyle(CockpitRowButtonStyle())
            .help(String(localized: "Jev: Verlauf, Freigaben und Notaus", bundle: .main))
            .accessibilityIdentifier("agents.decisions.toggle")
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(CockpitSignal.stroke).frame(height: 1) }
        .task(id: jev.recent.count) {
            verdictsToday = jev.recent.count { Calendar.current.isDateInToday($0.at) }
        }
    }

    /// The bridge's clock invalidates the view each minute; windows are assessed at real now.
    private var window: String? {
        _ = bridge.observedAt
        return SidebarUsageLine.modelWindowEntries(SidebarUsageFooter.lines(bridge.allRows, now: Date())).first
            .map { "\($0.name) \($0.texts.joined(separator: " · "))" }
    }
}
