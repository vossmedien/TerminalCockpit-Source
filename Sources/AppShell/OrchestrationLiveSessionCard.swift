import DesignSystem
import SwiftUI

/// A live session need not be selected for supervision to appear in the running board.
struct OrchestrationLiveSessionCard: View {
    let session: WorkspaceSession
    let status: SessionStatus
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(session.project).font(.headline).lineLimit(1)
            Text(session.session).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            Text(session.model).font(.caption.monospaced()).lineLimit(1)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(.quaternary.opacity(0.8), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                SessionStatusLabel(status: status, font: .caption.weight(.medium))
                Spacer(minLength: 4)
                Button(
                    String(localized: "Session öffnen", bundle: .main),
                    systemImage: "arrow.up.forward.app",
                    action: open,
                )
                .labelStyle(.iconOnly)
                .help(String(localized: "Session öffnen", bundle: .main))
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: CockpitRadius.tile))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(session.project) · \(session.session), \(status.title)")
    }
}
