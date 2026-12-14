import CoreDomain
import DesignSystem
import SwiftUI

/// Tile popover section to inspect or switch the session's native agent mode (`Standard`, `Plan`, `Teamwork`, `Goal`).
struct SessionAgentModeMenu: View {
    let session: WorkspaceSession
    let onSelect: () -> Void

    private var modesStore = CockpitSessionAgentModes.shared

    var body: some View {
        let provider = RuntimeProviderDescriptor.provider(for: session)
        let supported = RuntimeProviderDescriptor.agentModeSupport(for: provider).supportedModes
        let active = modesStore.effectiveMode(
            for: session.id,
            link: CockpitWorkerLinks.shared.links[session.id],
        )
        VStack(alignment: .leading, spacing: 2) {
            ForEach(supported, id: \.self) { mode in
                Button {
                    modesStore.set(mode, for: session.id)
                    onSelect()
                } label: {
                    HStack(spacing: CockpitSpacing.xSmall) {
                        Image(systemName: active == mode ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(active == mode ? CockpitSignal.info : CockpitSignal.secondary)
                        Text(mode.title)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: CockpitLayout.minimumInteractiveSize, alignment: .leading)
                    .padding(.horizontal, CockpitSpacing.small)
                }
                .buttonStyle(CockpitRowButtonStyle())
            }
        }
    }
}
