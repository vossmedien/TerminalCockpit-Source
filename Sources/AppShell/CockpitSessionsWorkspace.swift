import DesignSystem
import SwiftUI

/// The session grid and its contextual history share a workspace and retain identity on resize. The
/// column is the general history filtered to the grid's sessions; "↗" opens the whole history.
struct CockpitSessionsWorkspace<Content: View, History: View>: View {
    let showsHistory: Bool
    let closeHistory: () -> Void
    let openFullHistory: () -> Void
    @ViewBuilder let content: () -> Content
    @ViewBuilder let history: () -> History

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 1100
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                content().frame(maxWidth: .infinity, maxHeight: .infinity)
                if showsHistory {
                    Divider()
                    VStack(spacing: 0) {
                        HStack(spacing: CockpitSpacing.xSmall) {
                            Label("Sessionverlauf", systemImage: "clock.arrow.circlepath")
                                .font(.headline).foregroundStyle(CockpitSignal.paper)
                            Spacer()
                            Button("Ganzen Verlauf öffnen", systemImage: "arrow.up.forward", action: openFullHistory)
                                .labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle())
                                .help("Ganzen Verlauf öffnen (⌘Y)")
                            Button("Verlauf schließen", systemImage: "xmark", action: closeHistory)
                                .labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle())
                                .help("Verlauf schließen")
                        }
                        .padding(.horizontal, CockpitSpacing.medium).padding(.vertical, CockpitSpacing.xSmall)
                        Divider()
                        history()
                    }
                    .background(CockpitSignal.ink)
                    .frame(
                        width: wide ? min(560, geometry.size.width * 0.42) : nil,
                        height: wide ? nil : max(320, geometry.size.height * 0.52),
                    )
                }
            }
        }
    }
}
