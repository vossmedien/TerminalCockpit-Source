import DesignSystem
import SwiftUI

/// Shows in the header that YOLO mode confirms yes/no questions on its own.
struct OrchestrationYoloBadge: View {
    let keepsSensitive: Bool

    var body: some View {
        Label(String(localized: "YOLO", bundle: .main), systemImage: "bolt.fill")
            .font(.caption.weight(.bold))
            .foregroundStyle(CockpitSignal.workingText)
            .padding(.horizontal, 9).frame(height: 22)
            .background { Capsule().strokeBorder(CockpitSignal.working.opacity(0.6)) }
            .help(keepsSensitive
                ? String(
                    localized: "YOLO an: Ja/Nein-Fragen werden automatisch bestätigt, außer Geld und Zugangsdaten.",
                    bundle: .main,
                )
                : String(
                    localized: "YOLO an: Ja/Nein-Fragen werden automatisch bestätigt, auch ohne Schutzliste.",
                    bundle: .main,
                ))
            .accessibilityLabel(String(localized: "YOLO-Modus an", bundle: .main))
    }
}
