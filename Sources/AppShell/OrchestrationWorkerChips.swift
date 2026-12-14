import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// A worker a session handed work to, with the same state words and colours as the canvas edge.
struct OrchestrationWorker: Identifiable, Equatable {
    let id: SessionID
    let title: String
    let state: CanvasWorkerState

    /// Workers of `parent`, from the Cockpit's worker links; closed workers without a result go.
    static func workers(
        of parent: SessionID, links: [SessionID: WorkerLink], sessions: [WorkspaceSession],
    ) -> [Self] {
        links.filter { $0.value.parent == parent }.compactMap { worker, link in
            let session = sessions.first { $0.id == worker }
            guard let state = CanvasGraphBuilder.state(of: link, present: session != nil) else { return nil }
            return Self(id: worker, title: session?.session ?? link.provider, state: state)
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

/// The workers of a project row, each connected to it by an arrow and showing its state. A chip
/// opens its worker; more than three are summed up per state and open the requester's worker list.
struct OrchestrationWorkerChips: View {
    let workers: [OrchestrationWorker]
    @Environment(\.workerActivity) private var activity
    @State private var showsList = false

    var body: some View {
        HStack(spacing: 6) {
            if workers.count <= 3 {
                ForEach(workers) { worker in
                    Button { activity.openSession(worker.id) } label: {
                        chip(title: worker.title, state: worker.state)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Worker öffnen", bundle: .main))
                    .accessibilityLabel(String(
                        localized: "Worker \(worker.title): \(worker.state.title)", bundle: .main,
                    ))
                }
            } else {
                Button { showsList = true } label: {
                    HStack(spacing: 6) {
                        ForEach(Self.groups(workers), id: \.state) { group in
                            chip(title: String(localized: "\(group.count) Worker", bundle: .main), state: group.state)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help(String(localized: "Alle Worker anzeigen", bundle: .main))
                .accessibilityLabel(String(localized: "\(workers.count) Worker anzeigen", bundle: .main))
                .cockpitPopover(isPresented: $showsList, arrowEdge: .bottom) {
                    if let parent {
                        WorkerActivityList(
                            scope: .workers(of: parent), title: String(localized: "Worker", bundle: .main),
                            dismiss: { showsList = false },
                        )
                    }
                }
            }
        }
    }

    /// The requester these workers report to, as the activity list knows it.
    private var parent: SessionID? {
        activity.parentID(forWorkerIDs: Set(workers.map(\.id)))
    }

    /// Workers counted per state, in the order the states first appear.
    nonisolated static func groups(_ workers: [OrchestrationWorker]) -> [(state: CanvasWorkerState, count: Int)] {
        var result: [(state: CanvasWorkerState, count: Int)] = []
        for worker in workers {
            if let index = result.firstIndex(where: { $0.state == worker.state }) {
                result[index].count += 1
            } else {
                result.append((worker.state, 1))
            }
        }
        return result
    }

    private func chip(title: String, state: CanvasWorkerState) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
            Text(title).lineLimit(1)
            Text(state.title).foregroundStyle(state.color).fontWeight(.medium).fixedSize()
        }
        .font(.caption)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(state.color.opacity(0.1), in: Capsule())
        .accessibilityElement(children: .ignore)
    }
}
