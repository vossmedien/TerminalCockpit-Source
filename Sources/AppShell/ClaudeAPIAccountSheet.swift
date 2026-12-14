import CockpitInboxFeature
import DesignSystem
import SessionInsightFeature
import SwiftUI

/// The key is entered here only, never read back into a text field.
struct ClaudeAPIAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    let controller: ClaudeAccountsController
    let account: ClaudeAccount?
    @State private var name: String
    @State private var secret = ""
    @State private var workspaceID: String
    @State private var saving = false

    init(controller: ClaudeAccountsController, account: ClaudeAccount? = nil) {
        self.controller = controller
        self.account = account
        _name = State(initialValue: account?.alias.replacingOccurrences(of: " · API-Abrechnung", with: "") ?? "")
        _workspaceID = State(initialValue: account?.workspaceID ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(String(localized: "Claude-API-Konto", bundle: .main), systemImage: "key.fill")
                .font(.cockpitSignal(.title2))
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    TextField(String(localized: "Name des Kontos", bundle: .main), text: $name)
                        .textFieldStyle(.plain).padding(.horizontal, CockpitSpacing.small).frame(minHeight: 32)
                        .cockpitSignalTextField()
                    SecureField(String(localized: "API-Schlüssel", bundle: .main), text: $secret)
                        .textFieldStyle(.plain).padding(.horizontal, CockpitSpacing.small).frame(minHeight: 32)
                        .cockpitSignalTextField()
                        .accessibilityIdentifier("claude-api-key")
                    if account != nil {
                        Text(String(
                            localized: "Leer lassen, um den gespeicherten Schlüssel beizubehalten.",
                            bundle: .main,
                        ))
                        .font(.caption).foregroundStyle(CockpitSignal.secondary)
                    }
                    TextField(String(localized: "Workspace-ID (optional)", bundle: .main), text: $workspaceID)
                        .textFieldStyle(.plain).padding(.horizontal, CockpitSpacing.small).frame(minHeight: 32)
                        .cockpitSignalTextField()
                        .accessibilityIdentifier("claude-api-workspace")
                    Text(String(
                        localized: """
                        Nur für Schlüssel mit mehreren Workspaces erforderlich. \
                        Format: wrkspc_ und Buchstaben/Ziffern.
                        """,
                        bundle: .main,
                    ))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
                    Text(String(
                        localized: """
                        Der Schlüssel wird kontogebunden im macOS-Schlüsselbund gespeichert. \
                        API-Zugang und Guthaben sind noch nicht geprüft.
                        """,
                        bundle: .main,
                    ))
                    .font(.callout).foregroundStyle(CockpitSignal.secondary)
                    Text(String(localized: "API-Abrechnung · native programmatische Sessions", bundle: .main))
                        .font(.caption).foregroundStyle(CockpitSignal.secondary)
                    if let notice = controller.notice {
                        Text(notice).font(.callout).foregroundStyle(CockpitSignal.actionText).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            HStack {
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { secret = ""; dismiss() }
                    .keyboardShortcut(.cancelAction).buttonStyle(CockpitSignalCapsuleButtonStyle())
                Button(String(localized: "Sichern", bundle: .main)) { save() }
                    .buttonStyle(CockpitSignalActionButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || (account == nil && secret.isEmpty) || !ClaudeAccount.isValidWorkspaceID(workspaceID))
            }
        }
        .padding(24)
        .cockpitResizableSheet(minWidth: 400, idealWidth: 500, minHeight: 320, idealHeight: 400)
        .disabled(saving).interactiveDismissDisabled(saving)
        .overlay {
            if saving {
                ProgressView()
            }
        }
        .onDisappear { secret = "" }
    }

    private func save() {
        let entered = secret
        secret = ""
        saving = true
        Task { @MainActor in
            let succeeded = await controller.saveAPI(
                alias: name, key: entered, workspaceID: workspaceID, id: account?.id,
            )
            saving = false
            if succeeded {
                dismiss()
            }
        }
    }
}
