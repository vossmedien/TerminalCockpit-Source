import DesignSystem
import Foundation
import SwiftUI

struct RecoveryDecisionSheet: View {
    let gate: CockpitRecoveryDecisionGate
    let restore: () -> Void
    let openSafely: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(
                String(localized: "Beim Start angehalten", bundle: .main),
                systemImage: "exclamationmark.shield",
            )
            .font(.cockpitSignal(.title3))
            ScrollView {
                Text(message)
                    .foregroundStyle(CockpitSignal.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            HStack {
                Button(String(localized: "Alles fortsetzen", bundle: .main), action: restore)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                Spacer()
                Button(String(localized: "Sicher öffnen", bundle: .main), action: openSafely)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(CockpitSignalActionButtonStyle())
            }
        }
        .padding(24)
        .cockpitResizableSheet(minWidth: 420, idealWidth: 520, minHeight: 190, idealHeight: 240)
        .interactiveDismissDisabled()
        .accessibilityElement(children: .contain)
    }

    private var message: String {
        let crash = gate.previousLaunchCrashed
            ? String(localized: "Beim letzten Lauf wurde der Abschlussmarker nicht entfernt. ", bundle: .main)
            : ""
        let hold = String(
            localized: "Nichts wird automatisch fortgesetzt, bis du dich entscheidest.",
            bundle: .main,
        )
        return crash + hold + (gate.heldWork.map { " " + $0.summary } ?? "")
    }
}
