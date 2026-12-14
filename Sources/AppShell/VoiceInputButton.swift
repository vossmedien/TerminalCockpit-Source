import DesignSystem
import Foundation
import SwiftUI

struct VoiceInputButton: View {
    let isRecording: Bool
    let canDictate: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(
                isRecording ? String(localized: "Diktat läuft", bundle: .main) : String(
                    localized: "Diktat starten",
                    bundle: .main,
                ),
                systemImage: isRecording ? "record.circle.fill" : "mic",
            )
            .labelStyle(.iconOnly)
        }
        .buttonStyle(CockpitIconButtonStyle(isActive: isRecording))
        .foregroundStyle(isRecording ? Color.red : Color.secondary)
        .disabled(!canDictate)
        .help(isRecording ? String(localized: "Diktat stoppen und einfügen", bundle: .main) : String(
            localized: "Zum Diktieren klicken",
            bundle: .main,
        ))
        .accessibilityLabel(isRecording ? String(localized: "Diktat läuft. Stoppen und einfügen", bundle: .main) :
            String(
                localized: "Diktat für diese Session starten",
                bundle: .main,
            ))
    }
}
