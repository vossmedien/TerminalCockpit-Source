import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// The sessions' progress beside the tiles: who needs the user, what runs and how far each list
/// is, without leaving the grid or the canvas. Opened with ⌥⌘0.
struct ProgressInspector: View {
    let sessions: [CanvasSessionInput]
    let open: (SessionID) -> Void
    @State private var unfolded: Set<ProgressLane> = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CockpitSpacing.large) {
                Text(String(localized: "Fortschritt", bundle: .main))
                    .font(.cockpitSignal(.title3)).foregroundStyle(CockpitSignal.paper)
                    .accessibilityAddTraits(.isHeader)
                ForEach(ProgressLane.lanes(sessions), id: \.lane) { lane, members in
                    if !members.isEmpty {
                        laneView(lane, members)
                    }
                }
            }
            .padding(CockpitSpacing.medium)
        }
        .background(CockpitSignal.ink)
        .navigationTitle(String(localized: "Fortschritt", bundle: .main))
    }

    private func laneView(_ lane: ProgressLane, _ members: [CanvasSessionInput]) -> some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            Button {
                if lane.isFolded, unfolded.remove(lane) == nil {
                    unfolded.insert(lane)
                }
            } label: {
                HStack {
                    Text(lane.title).font(.cockpitSignal(.headline)).foregroundStyle(CockpitSignal.paper)
                    Text(verbatim: "\(members.count)").font(.subheadline.monospacedDigit())
                        .foregroundStyle(CockpitSignal.secondary)
                    Spacer()
                    if lane.isFolded {
                        Image(systemName: unfolded.contains(lane) ? "chevron.up" : "chevron.down")
                            .foregroundStyle(CockpitSignal.secondary)
                    }
                }
                .padding(.vertical, CockpitSpacing.xSmall)
            }
            .buttonStyle(CockpitRowButtonStyle(showsHover: lane.isFolded))
            if !lane.isFolded || unfolded.contains(lane) {
                ForEach(members, id: \.id) { session in
                    ProgressLaneCard(session: session) { open(session.id) }
                }
            }
        }
    }
}

/// One session: who it is, what it does, and its list, or what stands in for one.
struct ProgressLaneCard: View {
    let session: CanvasSessionInput
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(session.project).font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    // The shared status's colour, as on the canvas card: a limit is grey, not red.
                    Text(CanvasText.statusLine(session)).font(.caption.weight(.medium))
                        .foregroundStyle(session.shared?.color ?? session.status.color).lineLimit(1)
                }
                Text(session.title).font(.callout.weight(.semibold)).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                if let checklist = session.checklist {
                    CanvasChecklistView(checklist: checklist)
                } else {
                    CanvasDetailLine(detail: CanvasText.detail(session))
                    Text(String(localized: "keine Liste", bundle: .main))
                        .font(.caption2).foregroundStyle(CockpitSignal.secondary)
                }
            }
            .padding(CockpitSpacing.small)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cockpitSignalSurface(radius: CockpitSignal.rowRadius)
        }
        .buttonStyle(CockpitRowButtonStyle())
    }
}

/// The progress column's state, shared by the window and the View menu.
enum ProgressInspectorSetting {
    static let key = "cockpit.progress.inspector"
}

/// The column wherever the window is; ⌥⌘0 in the View menu opens and closes it.
struct ProgressInspectorHost: ViewModifier {
    /// Read only while the column is open: building it costs as much as the canvas does.
    let sessions: () -> [CanvasSessionInput]
    let open: (SessionID) -> Void
    @AppStorage(ProgressInspectorSetting.key) private var isPresented = false

    func body(content: Content) -> some View {
        content
            .inspector(isPresented: $isPresented) {
                if isPresented {
                    ProgressInspector(sessions: sessions(), open: open)
                        .inspectorColumnWidth(min: 280, ideal: 320, max: 420)
                }
            }
    }
}
