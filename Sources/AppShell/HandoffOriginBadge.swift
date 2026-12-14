import Foundation
import PersistenceAPI
import SwiftUI

struct HandoffOriginBadge: View {
    let origin: PersistedHandoffOrigin

    var body: some View {
        Label(String(localized: "Neue Übergabe", bundle: .main), systemImage: "arrow.right.circle.fill")
            .font(.caption.weight(.medium))
            .foregroundStyle(.tint)
            .lineLimit(1)
            .help("Neue Session · übergeben von \(origin.sessionName) · \(origin.accountName)")
            .accessibilityLabel(
                "Neue Session, übergeben von \(origin.sessionName), Account \(origin.accountName)",
            )
    }
}
