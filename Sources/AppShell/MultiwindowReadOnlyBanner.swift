import DesignSystem
import Foundation
import SwiftUI

struct MultiwindowReadOnlyBanner: View {
    var body: some View {
        CockpitSignalBand(
            role: .info,
            title: String(localized: "Zweitfenster · Sessions laufen sicher im Hauptfenster", bundle: .main),
        ) {
            EmptyView()
        }
        .frame(maxWidth: 520)
        .help(String(
            localized: "Schließe das Hauptfenster, um dieses Fenster automatisch zu übernehmen.",
            bundle: .main,
        ))
        .accessibilityHint(String(
            localized: "Verhindert doppelte Terminalsteuerung über mehrere Fenster",
            bundle: .main,
        ))
    }
}
