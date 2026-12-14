import CockpitInboxFeature
import DesignSystem
import Foundation
import SwiftUI

extension AccountDoctorSheet {
    func readiness(_ systemCheck: ActiveAccountSystemCheck) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Label(
                        String(localized: "Lokaler, profilgebundener Check", bundle: .main),
                        systemImage: "stethoscope",
                    )
                    .font(.headline)
                    Text(readinessScopeText)
                        .fixedSize(horizontal: false, vertical: true)
                    Label(
                        readinessNetworkText,
                        systemImage: "network",
                    )
                    .foregroundStyle(CockpitSignal.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            HStack {
                Spacer()
                Button(String(localized: "Systemcheck starten", bundle: .main), systemImage: "play.fill") {
                    controller.startSystemCheck()
                }
                .buttonStyle(CockpitSignalActionButtonStyle())
                .keyboardShortcut(.defaultAction)
                .accessibilityHint(String(
                    localized: "Startet codex doctor für das ausgewählte isolierte Accountprofil.",
                    bundle: .main,
                ))
            }
        }
        .padding(24)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Systemcheck für \(systemCheck.alias) vorbereiten", bundle: .main))
    }

    private var readinessScopeText: String {
        String(
            localized: """
            Codex prüft ausschließlich das isolierte Profil dieses Accounts. \
            Terminal Cockpit zeigt weder Roh-JSON noch interne Detailwerte und führt keine Reparatur automatisch aus.
            """,
            bundle: .main,
        )
    }

    private var readinessNetworkText: String {
        String(
            localized: """
            Der Check kann Erreichbarkeitstests zu den vom Profil verwendeten Anbieter-Endpunkten \
            durchführen.
            """,
            bundle: .main,
        )
    }
}
