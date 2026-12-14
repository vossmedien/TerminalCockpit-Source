import DesignSystem
import Foundation
import SwiftUI

struct ProjectDropOverlay: View {
    let isTargeted: Bool

    var body: some View {
        if isTargeted {
            ZStack {
                Rectangle().fill(.clear).cockpitAccentWash()
                VStack(spacing: CockpitSpacing.medium) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 36, weight: .medium))
                        .foregroundStyle(CockpitSignal.info)
                    Text(String(localized: "Projektordner hinzufügen", bundle: .main))
                        .font(.cockpitSignal(.headline))
                        .foregroundStyle(CockpitSignal.paper)
                    Text(String(localized: "Beim Ablegen wird automatisch der Repository-Root erkannt.", bundle: .main))
                        .font(.callout)
                        .foregroundStyle(CockpitSignal.secondary)
                }
                .padding(CockpitSpacing.xLarge)
                .cockpitOverlaySurface(
                    in: RoundedRectangle(cornerRadius: CockpitRadius.panel, style: .continuous),
                )
            }
            .overlay {
                RoundedRectangle(cornerRadius: CockpitRadius.panel)
                    .stroke(CockpitSignal.info, style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                    .padding(CockpitSpacing.small)
            }
            .allowsHitTesting(false)
            .accessibilityLabel("Projektordner hier ablegen")
        }
    }
}
