import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// A session's own task list in the detail panel: one row per step, done with a mint check, the
/// running one with the working arc, open ones as an empty ring. Read only; the CLI keeps the list.
struct CanvasChecklistView: View {
    let checklist: SessionChecklist

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(checklist.items) { item in
                HStack(spacing: 8) {
                    CanvasStatusDot(state: state(item.state), size: 16)
                    Text(item.state == .active ? item.activeTitle ?? item.title : item.title)
                        .font(.system(size: 13, weight: item.state == .active ? .semibold : .regular))
                        .foregroundStyle(item.state == .pending ? CockpitSignal.secondary : CockpitSignal.paper)
                        .lineLimit(2)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(CanvasChecklistText.accessibility(checklist))
    }

    private func state(_ state: SessionChecklist.State) -> CanvasSignalState {
        switch state {
        case .done: .done
        case .active: .working
        case .pending: .idle
        }
    }
}

/// One segment per task: done in mint, the running one in the working colour, open ones on the track.
/// Drawn with `CanvasCardGeometry.segment`.
struct CanvasChecklistBar: View {
    let items: [SessionChecklist.Item]

    var body: some View {
        Canvas { context, size in
            let bar = CGRect(origin: .zero, size: size)
            for (index, item) in items.enumerated() {
                let segment = CanvasCardGeometry.segment(index, of: items.count, in: bar)
                context.fill(
                    Path(roundedRect: segment, cornerRadius: size.height / 2), with: .color(color(for: item.state)),
                )
            }
        }
        .frame(maxWidth: .infinity).frame(height: CanvasCardGeometry.barHeight)
        .accessibilityHidden(true)
    }

    private func color(for state: SessionChecklist.State) -> Color {
        switch state {
        case .done: CockpitSignal.done
        case .active: CockpitSignal.working
        case .pending: CockpitSignal.trackOff
        }
    }
}

enum CanvasChecklistText {
    static func accessibility(_ checklist: SessionChecklist) -> String {
        let count = String(localized: "Aufgaben \(checklist.done) von \(checklist.total) erledigt", bundle: .main)
        guard let active = checklist.activeItem else { return count }
        return count + ", " + String(localized: "jetzt: \(active.activeTitle ?? active.title)", bundle: .main)
    }

    /// Finished lists stay on the card for half an hour, then the card goes back to its goal.
    static let finishedShown: TimeInterval = 30 * 60

    static func shown(_ checklist: SessionChecklist?, now: Date = Date()) -> SessionChecklist? {
        guard let checklist else { return nil }
        if let completed = checklist.completedAt, now.timeIntervalSince(completed) > finishedShown {
            return nil
        }
        return checklist
    }
}
