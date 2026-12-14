import DesignSystem
import SwiftUI

/// Compact rows retain the workspace's session order, without attaching a terminal renderer.
struct MinimizedSessionTray: View {
    let sessions: [WorkspaceSession]
    let runtimeStore: WorkspaceSessionRuntimeStore
    let restore: (WorkspaceSession) -> Void
    @Environment(\.sessionStatusProvider) private var statusProvider

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            Label("Minimiert (\(sessions.count))", systemImage: "minus.rectangle")
                .font(.cockpitSignal(.headline))
                .foregroundStyle(CockpitSignal.paper)
            ForEach(sessions) { session in
                row(session)
            }
        }
        .padding(CockpitSpacing.medium)
        .cockpitSignalSurface()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Minimierte Sessions")
    }

    private func row(_ session: WorkspaceSession) -> some View {
        let activity = runtimeStore.runtime(for: session.id)?.activity ?? session.activity
        let status = statusProvider?(session.id)
        return HStack(spacing: CockpitSpacing.medium) {
            if let status {
                SessionStatusMark(status: status, size: 14)
            } else {
                Image(systemName: activity.symbol).foregroundStyle(activity.color)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(session.session).font(.body.weight(.semibold)).lineLimit(1)
                    .foregroundStyle(CockpitSignal.paper)
                Text("\(session.project) · \(status?.title ?? activity.title)")
                    .font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Wiederherstellen", systemImage: "arrow.up.left.and.arrow.down.right") { restore(session) }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .fixedSize()
                .help("Session wieder als große Kachel anzeigen")
                .accessibilityLabel("Session \(session.session) wiederherstellen")
                .accessibilityIdentifier("session.restore.\(session.id.rawValue.uuidString)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityValue(status?.title ?? activity.title)
    }
}
