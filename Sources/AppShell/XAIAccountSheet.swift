import CockpitInboxFeature
import CodexAPI
import DesignSystem
import SwiftUI

/// A catalog must be read with the transient inference key before a new xAI profile is persisted.
struct XAIAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    let loadModels: (String) async -> [CodexModelOption]
    let save: (String, String, String) async -> Bool
    let errorMessage: () -> String?
    @State private var alias = "xAI"
    @State private var apiKey = ""
    @State private var models: [CodexModelOption] = []
    @State private var selectedModel = ""
    @State private var saveError: String?
    @State private var isLoading = false
    @State private var isSaving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(String(localized: "xAI-Account hinzufügen", bundle: .main), systemImage: "key.fill")
                .font(.cockpitSignal(.title3))
            Text(
                String(
                    localized: "xAI erhält ein separates Codex-Profil. Der Schlüssel bleibt im macOS-Schlüsselbund.",
                    bundle: .main,
                ),
            )
            .foregroundStyle(CockpitSignal.secondary)
            Form {
                TextField(String(localized: "Account-Alias", bundle: .main), text: $alias)
                SecureField(String(localized: "xAI API-Schlüssel", bundle: .main), text: $apiKey)
                if !models.isEmpty {
                    Picker(String(localized: "Modell", bundle: .main), selection: $selectedModel) {
                        ForEach(models) { Text($0.displayName).tag($0.model) }
                    }
                }
                if let saveError {
                    Text(saveError).font(.caption).foregroundStyle(CockpitSignal.actionText)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .disabled(isLoading || isSaving)
            HStack {
                Button(String(localized: "Modelle laden", bundle: .main), action: fetchModels)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .disabled(!canLoad)
                if isLoading {
                    AccountBusyIndicator()
                }
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction).buttonStyle(CockpitSignalCapsuleButtonStyle())
                Button(String(localized: "Anlegen", bundle: .main), action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .disabled(!canSubmit)
            }
            .disabled(isLoading || isSaving)
        }
        .padding(24)
        .cockpitResizableSheet(minWidth: 420, idealWidth: 520, minHeight: 280, idealHeight: 380)
        .interactiveDismissDisabled(isLoading || isSaving)
        .onDisappear { apiKey = "" }
    }

    private var trimmedAlias: String {
        alias.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canLoad: Bool {
        apiKey.hasPrefix("xai-") && apiKey.count > 8 && !apiKey.contains(where: \.isWhitespace)
    }

    private var canSubmit: Bool {
        !trimmedAlias.isEmpty && canLoad && !selectedModel.isEmpty
    }

    private func fetchModels() {
        guard canLoad, !isLoading else { return }
        isLoading = true
        saveError = nil
        Task { @MainActor in
            let result = await loadModels(apiKey)
            models = result
            selectedModel = result.first(where: \.isDefault)?.model ?? result.first?.model ?? ""
            if result.isEmpty {
                saveError = errorMessage() ?? String(
                    localized: "Die xAI-Modelle konnten nicht geladen werden.",
                    bundle: .main,
                )
            }
            isLoading = false
        }
    }

    private func submit() {
        guard canSubmit, !isSaving else { return }
        isSaving = true
        saveError = nil
        Task { @MainActor in
            if await save(trimmedAlias, apiKey, selectedModel) {
                apiKey = ""
                dismiss()
            } else {
                saveError = errorMessage() ?? String(
                    localized: "Der xAI-Account konnte nicht angelegt werden.",
                    bundle: .main,
                )
                isSaving = false
            }
        }
    }
}
