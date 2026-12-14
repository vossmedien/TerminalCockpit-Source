import CoreDomain
import DesignSystem
import OpenCodeAdapter
import SwiftUI

/// One OpenCode account row in the account window, aligned with the Claude and Codex rows: identity,
/// isolated home, sign-in state with code, link and cancel, and its own models.
struct OpenCodeAccountRow: View {
    let account: OpenCodeAccountIdentity
    @Bindable var detail: OpenCodeAccountController
    let signingIn: Bool
    let rename: () -> Void
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon)
                    .font(.title3).foregroundStyle(tint).frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.alias).font(.headline)
                    Text(detail.installationDetail).font(.callout).foregroundStyle(.secondary)
                    Text(detail.profileDetail).font(.caption).foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Text(detail.authenticationDetail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                chip
                if signingIn || detail.isLoggingIn {
                    AccountBusyIndicator()
                    Text(String(localized: "Anmeldung im Browser …", bundle: .main)).font(.caption)
                    Button(String(localized: "Abbrechen", bundle: .main)) {
                        OpenCodeAccountsController.shared.cancelSignIn(account.id)
                    }
                    .accessibilityIdentifier("accounts.opencode.login.cancel")
                    .help(String(localized: "Beendet nur die Anmeldung dieses Kontos.", bundle: .main))
                } else if detail.isAuthenticated == false {
                    Button(String(localized: "Anmelden", bundle: .main)) {
                        Task { await OpenCodeAccountsController.shared.signIn(account.id) }
                    }
                    .disabled(detail.isInstalled != true)
                    .accessibilityIdentifier("accounts.opencode.login")
                } else if !detail.isConnected {
                    Button(String(localized: "Profil verbinden", bundle: .main)) {
                        Task { await OpenCodeAccountsController.shared.connect(account.id) }
                    }
                    .disabled(detail.isInstalled != true)
                    .accessibilityIdentifier("accounts.opencode.connect")
                }
                Menu {
                    Button(String(localized: "Konto umbenennen …", bundle: .main), action: rename)
                    Button(String(localized: "Konto entfernen", bundle: .main), role: .destructive, action: remove)
                } label: {
                    Text(String(localized: "Kontoaktionen", bundle: .main))
                }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityIdentifier("accounts.opencode.menu")
                .help(String(localized: "OpenCode-Konto verwalten", bundle: .main))
            }
            AccountPlanCapsuleView(
                facts: .openCode(account.id, usage: AccountPlanFacts.usage(account.id)), accountID: account.id,
            )
            .padding(.leading, 44)
            if detail.isInstalled == false, let installURL = URL(string: "https://opencode.ai/docs/") {
                Link(
                    String(localized: "OpenCode installieren – offizielle Anleitung", bundle: .main),
                    destination: installURL,
                )
                .font(.caption)
            }
            if let challenge = detail.challenge {
                challengeView(challenge)
            }
            if let notice = detail.notice {
                Text(notice).font(.caption).foregroundStyle(CockpitSignal.info)
            }
            Text(catalogSummary).font(.caption).foregroundStyle(.secondary)
            DisclosureGroup(String(localized: "Modelle dieses Kontos", bundle: .main)) {
                if detail.liveModels.isEmpty {
                    ForEach(detail.models, id: \.qualifiedID) { model in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.name).font(.callout)
                            Text(model.qualifiedID + " · " + Self.policy(model.dataPolicy))
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
                    }
                } else {
                    ForEach(detail.liveModels, id: \.qualifiedID) { model in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.displayName).font(.callout)
                            Text(model.qualifiedID + " · " + Self.providerLabel(model.providerPrefix))
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
                    }
                }
            }
            .font(.caption)
            .accessibilityIdentifier("accounts.opencode.models")
        }
        .padding(.vertical, 10)
    }

    private var icon: String {
        detail.isAuthenticated ? "checkmark.circle.fill" : "person.crop.circle.badge.exclamationmark"
    }

    private var tint: Color {
        (detail.isAuthenticated ? CockpitSignal.Role.done : .working).text
    }

    private var chip: AccountStatusChip {
        if detail.isAuthenticated {
            return AccountStatusChip(text: String(localized: "Angemeldet", bundle: .main), tone: .ok)
        }
        if detail.isInstalled == false {
            return AccountStatusChip(text: String(localized: "CLI fehlt", bundle: .main), tone: .problem)
        }
        return AccountStatusChip(text: String(localized: "Nicht angemeldet", bundle: .main), tone: .attention)
    }

    /// The CLI's device-login code for exactly this account; the button opens its own approval page.
    private func challengeView(_ challenge: OpenCodeDeviceChallenge) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Anmeldecode", bundle: .main))
                .font(.caption).foregroundStyle(.secondary)
            Text(verbatim: challenge.userCode)
                .font(.system(.title3, design: .monospaced).bold()).textSelection(.enabled)
            Link(String(localized: "Anmeldeseite öffnen", bundle: .main), destination: challenge.verificationURL)
            HStack(spacing: 6) {
                AccountBusyIndicator()
                Text(String(localized: "Warte auf Freigabe im Browser …", bundle: .main))
                    .foregroundStyle(CockpitSignal.secondary)
            }
            .accessibilityElement(children: .combine)
        }
        .accessibilityIdentifier("accounts.opencode.login.challenge")
    }

    private var catalogSummary: String {
        if !detail.liveModels.isEmpty {
            return String(
                localized: "\(detail.liveModels.count) Modelle von diesem Konto gemeldet (Zen und Go).",
                bundle: .main,
            )
        }
        return detail.catalogDetail
    }

    private static func providerLabel(_ prefix: String) -> String {
        prefix == "opencode-go" ? "OpenCode Go" : "OpenCode Zen"
    }

    private static func policy(_ policy: ModelDataPolicy) -> String {
        switch policy {
        case .zeroRetention: String(localized: "Keine Speicherung / kein Training", bundle: .main)
        case .training: String(localized: "Training möglich", bundle: .main)
        case .logging: String(localized: "Protokollierung", bundle: .main)
        case .unknown: String(localized: "Policy unbekannt – gesperrt", bundle: .main)
        }
    }
}

/// The small name sheet for adding and renaming an OpenCode account, like the Claude account flow.
struct OpenCodeAccountSheet: View {
    let title: String
    @State var alias: String
    let save: (String) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.cockpitSignal(.headline))
            TextField(String(localized: "Name des Kontos", bundle: .main), text: $alias)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("accounts.opencode.alias")
            HStack {
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { dismiss() }
                Button(String(localized: "Sichern", bundle: .main)) {
                    isSaving = true
                    Task {
                        let succeeded = await save(alias)
                        isSaving = false
                        if succeeded {
                            dismiss()
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(CockpitSignalActionButtonStyle())
                .disabled(isSaving || alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("accounts.opencode.save")
            }
        }
        .padding(20)
        .frame(minWidth: 380)
    }
}
