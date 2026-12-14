import CoreDomain
import DesignSystem
import PersistenceAPI
import ReleaseChannelFeature
import SwiftUI

struct SessionTileNarrowStatus: View {
    let status: SessionTilePresentationStatus
    let origin: PersistedHandoffOrigin?

    var body: some View {
        HStack(spacing: CockpitSpacing.xSmall) {
            Image(systemName: status.systemImage)
                .foregroundStyle(status.color)
                .help(status.title)
            if let origin {
                Image(systemName: "arrow.right.circle.fill")
                    .foregroundStyle(.tint)
                    .help("Übergeben von \(origin.sessionName) · \(origin.accountName)")
            }
        }
        .font(.caption.weight(.medium))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        guard let origin else {
            return String(localized: "Status: \(status.title)", bundle: .main)
        }
        return String(
            localized: "Status: \(status.title). Übergeben von \(origin.sessionName), Account \(origin.accountName)",
            bundle: .main,
        )
    }
}
