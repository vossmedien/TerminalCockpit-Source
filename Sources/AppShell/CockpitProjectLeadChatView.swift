import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// Closing this presentation cancels only history reading, never the native project parent.
struct CockpitProjectLeadChatView<Conversation: View>: View {
    let project: String
    let status: String
    let needsReopen: Bool
    let reopen: (UUID) async throws -> String
    @ViewBuilder let conversation: () -> Conversation
    @Environment(\.dismiss) private var dismiss
    @State private var reopening = false
    @State private var reopenID = UUID()
    @State private var notice: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: CockpitSpacing.small) {
                CockpitMonogram(project: project, size: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Projekt-Lead · \(project)").font(.cockpitSignal(.headline))
                        .foregroundStyle(CockpitSignal.paper)
                    Text(notice ?? status).font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
                Spacer()
                if needsReopen {
                    Button("Originalthread fortsetzen") {
                        reopening = true
                        Task {
                            defer { reopening = false }
                            do { notice = try await reopen(reopenID) }
                            catch { notice = error.localizedDescription }
                        }
                    }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle()).disabled(reopening)
                }
                Button("Schließen", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle())
                    .help(String(localized: "Schließen", bundle: .main))
                    .keyboardShortcut(.cancelAction)
            }.padding(.horizontal, CockpitSpacing.large).padding(.vertical, CockpitSpacing.medium)
            Divider()
            // A sheet gives this view its full height. Without an expanding conversation area,
            // SwiftUI centres the intrinsic stack and strands the transcript and composer in a
            // small middle band. One stack: a frame on the builder's tuple would apply to each part,
            // and the reply receipt above took half the sheet as empty space (vsmBooking, 13.10.2026).
            VStack(spacing: 0) { conversation() }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .cockpitResizableSheet(minWidth: 560, idealWidth: 980, minHeight: 440, idealHeight: 760)
        .background(CockpitSignal.ink)
    }
}
