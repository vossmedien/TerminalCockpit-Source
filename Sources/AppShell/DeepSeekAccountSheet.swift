import CockpitInboxFeature
import DesignSystem
import Foundation
import SwiftUI

struct DeepSeekAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    let save: (String, String) async -> Bool
    let errorMessage: () -> String?
    @State private var alias = "DeepSeek"
    @State private var apiKey = ""
    @State private var saveError: String?
    @State private var isSaving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(
                String(localized: "DeepSeek-Account hinzufügen", bundle: .main),
                systemImage: "key.fill",
            )
            .font(.cockpitSignal(.title3))
            Text(
                String(localized: "Für DeepSeek wird ein separates Codex-Profil angelegt.", bundle: .main)
                    + " "
                    + String(
                        localized: "Nur Modellanfragen ausdrücklich zugewiesener Sessions gehen an DeepSeek.",
                        bundle: .main,
                    )
                    + " "
                    + String(localized: "Der API-Schlüssel wird im macOS-Schlüsselbund gespeichert.", bundle: .main)
                    + " "
                    + String(localized: "Bestehende OpenAI-Profile bleiben unverändert.", bundle: .main),
            )
            .foregroundStyle(CockpitSignal.secondary)
            Form {
                TextField(String(localized: "Account-Alias", bundle: .main), text: $alias)
                    .accessibilityLabel(String(localized: "Alias des DeepSeek-Accounts", bundle: .main))
                SecureField(String(localized: "DeepSeek API-Schlüssel", bundle: .main), text: $apiKey)
                    .accessibilityLabel(String(localized: "DeepSeek API-Schlüssel", bundle: .main))
                if let saveError {
                    Text(saveError)
                        .font(.caption)
                        .foregroundStyle(CockpitSignal.actionText)
                        .accessibilityLabel(String(localized: "Fehler: \(saveError)", bundle: .main))
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .disabled(isSaving)
            HStack {
                if isSaving {
                    AccountBusyIndicator()
                }
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction).buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .accessibilityLabel(String(localized: "DeepSeek-Account nicht anlegen", bundle: .main))
                Button(String(localized: "Anlegen", bundle: .main), action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .accessibilityLabel(String(localized: "DeepSeek-Account anlegen", bundle: .main))
                    .disabled(!canSubmit)
            }
            .disabled(isSaving)
        }
        .padding(24)
        .cockpitResizableSheet(minWidth: 420, idealWidth: 520, minHeight: 280, idealHeight: 360)
        .interactiveDismissDisabled(isSaving)
        .onDisappear { apiKey = "" }
    }

    private var trimmedAlias: String {
        alias.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        !trimmedAlias.isEmpty
            && apiKey.hasPrefix("sk-")
            && apiKey.count > 3
            && !apiKey.contains(where: \.isWhitespace)
    }

    private func submit() {
        guard canSubmit, !isSaving else { return }
        isSaving = true
        saveError = nil
        Task { @MainActor in
            if await save(trimmedAlias, apiKey) {
                apiKey = ""
                dismiss()
            } else {
                saveError = errorMessage()
                    ?? String(localized: "Der DeepSeek-Account konnte nicht angelegt werden.", bundle: .main)
                isSaving = false
            }
        }
    }
}
