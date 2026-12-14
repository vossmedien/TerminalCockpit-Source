import CockpitInboxFeature
import CompanionAPI
import DesignSystem
import SwiftUI

/// "iPhone-Companion" in the settings: off by default, one level at a time, and a disconnect
/// that removes everything mirrored from iCloud.
struct CompanionSettingsSection: View {
    @State private var companion = CockpitCompanion.shared
    @State private var confirmsDisconnect = false
    @State private var showsPairing = false
    @State private var isConfirmed = false

    var body: some View {
        Section {
            Picker(String(localized: "iPhone darf", bundle: .main), selection: Binding(
                get: { companion.level }, set: { companion.setLevel($0) },
            )) {
                Text(String(localized: "Aus", bundle: .main)).tag(CompanionAccessLevel.off)
                Text(String(localized: "Nur lesen", bundle: .main)).tag(CompanionAccessLevel.readOnly)
                Text(String(localized: "Antworten", bundle: .main)).tag(CompanionAccessLevel.answer)
                Text(String(localized: "Steuern", bundle: .main)).tag(CompanionAccessLevel.steer)
            }
            Text(levelHelp)
                .font(.caption)
                .foregroundStyle(.secondary)
            Label(
                isConfirmed ? String(localized: "Sicher gekoppelt", bundle: .main)
                    : String(localized: "Noch nicht sicher gekoppelt", bundle: .main),
                systemImage: isConfirmed ? "checkmark.shield" : "iphone",
            )
            Button(String(localized: "iPhone koppeln …", bundle: .main)) { showsPairing = true }
                .disabled(isConfirmed || companion.isPairing)
            if let bridge = companion.existingBridge, companion.level != .off {
                LabeledContent(String(localized: "Letzter Abgleich", bundle: .main)) {
                    Text(bridge.lastSync.map { $0.formatted(date: .omitted, time: .standard) } ?? "–")
                }
                if let error = bridge.lastError {
                    Label(error, systemImage: "exclamationmark.icloud")
                        .foregroundStyle(CockpitSignal.workingText)
                }
            }
            Button(String(localized: "Companion trennen …", bundle: .main), role: .destructive) {
                confirmsDisconnect = true
            }
        } header: {
            Text(String(localized: "iPhone-Companion", bundle: .main))
        }
        .confirmationDialog(
            String(localized: "Companion trennen?", bundle: .main), isPresented: $confirmsDisconnect,
        ) {
            Button(String(localized: "Kopplung widerrufen", bundle: .main), role: .destructive) {
                Task { await companion.disconnect(); await refreshConfirmation() }
            }
        } message: {
            Text(String(
                localized: "Gerätefreigabe widerrufen. Companion ausschalten. Verschlüsselter Verlauf bleibt erhalten.",
                bundle: .main,
            ))
        }
        .cockpitSheet(isPresented: $showsPairing, onDismiss: { Task { await refreshConfirmation() } }, content: {
            CompanionMacPairingView(companion: companion)
        })
        .task { await refreshConfirmation() }
    }

    private func refreshConfirmation() async {
        let security = companion.security
        let validate = companion.accessValidator()
        let confirmed = await Task.detached { (try? security?.requireActiveChannel()) != nil }.value
        isConfirmed = confirmed && !companion.isPairing && companion.security === security
            && (try? validate()) != nil
    }

    private var levelHelp: String {
        switch companion.level {
        case .off:
            String(localized: "Nichts wird gespiegelt.", bundle: .main)
        case .readOnly:
            String(
                localized: "Sessions, Fragen und Orchestrator erscheinen auf dem iPhone; Befehle werden abgelehnt.",
                bundle: .main,
            )
        case .answer:
            String(localized: "Zusätzlich Rückfragen beantworten und mit dem Orchestrator sprechen.", bundle: .main)
        case .steer:
            String(
                localized: "Zusätzlich Anweisungen, Anhalten, Delegationen und Betriebsart – nach Bestätigung.",
                bundle: .main,
            )
        }
    }
}
