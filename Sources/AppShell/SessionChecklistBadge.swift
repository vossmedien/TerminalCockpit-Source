import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// "3/7" beside a tile's status while its session keeps a task list; the list opens as a popover.
struct SessionChecklistBadge: View {
    let sessionID: SessionID
    @State private var showsList = false

    var body: some View {
        if let checklist = CanvasChecklistText.shown(SessionChecklistMonitor.shared.lists[sessionID]) {
            Button { showsList.toggle() } label: {
                CockpitSignalBadge(
                    "\(checklist.done)/\(checklist.total)",
                    systemImage: checklist.isComplete ? "checkmark.circle.fill" : "checklist",
                    role: role(checklist),
                )
                .monospacedDigit()
            }
            .buttonStyle(CockpitRowButtonStyle(showsHover: false))
            .clipShape(Capsule())
            .help(CanvasChecklistText.accessibility(checklist))
            .accessibilityLabel(CanvasChecklistText.accessibility(checklist))
            .cockpitPopover(isPresented: $showsList, arrowEdge: .bottom) {
                SessionChecklistList(checklist: checklist)
            }
        }
    }

    private func role(_ checklist: SessionChecklist) -> CockpitSignal.Role {
        checklist.isComplete ? .done : checklist.activeItem == nil ? .muted : .working
    }
}

/// The session's own task list, read only: done items struck through, the running one bold with
/// what it does now, open ones plain.
struct SessionChecklistList: View {
    let checklist: SessionChecklist

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Aufgaben der Session", bundle: .main))
                .font(.cockpitSignal(.headline)).foregroundStyle(CockpitSignal.paper)
            HStack {
                Text(String(localized: "\(checklist.done) von \(checklist.total) erledigt", bundle: .main))
                Spacer()
                Text(checklist.completedAt ?? checklist.changedAt, format: .relative(presentation: .named))
            }
            .font(.caption).foregroundStyle(CockpitSignal.secondary)
            CanvasChecklistBar(items: checklist.items)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(checklist.items) { SessionChecklistRow(item: $0) }
                }
            }
            .frame(maxHeight: 300)
            Text(String(localized: "Liste der Session – nur lesbar", bundle: .main))
                .font(.caption2).foregroundStyle(CockpitSignal.secondary)
        }
        .padding(CockpitSpacing.medium)
        .frame(width: 380)
    }
}

private struct SessionChecklistRow: View {
    let item: SessionChecklist.Item

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .fontWeight(item.state == .active ? .semibold : .regular)
                    .strikethrough(item.state == .done)
                    .foregroundStyle(item.state == .done ? CockpitSignal.secondary : CockpitSignal.paper)
                if item.state == .active, let now = item.activeTitle {
                    Text(now).font(.caption).foregroundStyle(CockpitSignal.Role.working.text)
                }
                if !item.blockedBy.isEmpty, item.state != .done {
                    Label(
                        String(localized: "wartet auf #\(item.blockedBy.joined(separator: ", #"))", bundle: .main),
                        systemImage: "lock",
                    )
                    .font(.caption2).foregroundStyle(CockpitSignal.secondary)
                }
            }
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch item.state {
        case .done: "checkmark.circle.fill"
        case .active: "circle.inset.filled"
        case .pending: "circle"
        }
    }

    private var color: Color {
        switch item.state {
        case .done: CockpitSignal.Role.done.text
        case .active: CockpitSignal.Role.working.text
        case .pending: CockpitSignal.secondary
        }
    }
}
