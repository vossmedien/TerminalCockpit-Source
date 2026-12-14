import AccountFeature
import ClaudeCLIAdapter
import CockpitInboxFeature
import DesignSystem
import ReleaseChannelFeature
import SwiftUI

/// Claude Code accounts in the account window, with e-mail, plan and sign-in.
struct ClaudeAccountsSection: View {
    let controller = ClaudeAccountsController.shared
    /// Removal goes through the window's sheet, which names the sessions bound to the account (TC#102).
    var requestRemoval: (AccountRemovalCandidate) -> Void = { _ in }
    @State private var showsAPISetup = false
    @State private var editedAPIAccount: ClaudeAccount?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Claude Code", systemImage: "sparkles")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                Spacer()
                Button(String(localized: "Claude-API-Konto …", bundle: .main)) {
                    editedAPIAccount = nil; controller.notice = nil; showsAPISetup = true
                }
            }
            .padding(.top, 16).padding(.bottom, 6)
            if controller.accounts.isEmpty {
                Text(String(
                    localized: "Noch kein Claude-Konto. Unten „Claude Code“ wählen, Namen eingeben und anmelden.",
                    bundle: .main,
                ))
                .font(.callout).foregroundStyle(.secondary).padding(.vertical, 10)
            }
            ForEach(controller.accounts) { account in
                VStack(alignment: .leading, spacing: 4) {
                    if account.isAPI {
                        apiRow(account)
                    } else {
                        row(account)
                    }
                    checkArea(account)
                }
                .accountCard()
                .padding(.bottom, 8)
            }
        }
        .task { await controller.refreshStatuses() }
        .cockpitSheet(isPresented: $showsAPISetup) {
            ClaudeAPIAccountSheet(controller: controller)
        }
        .cockpitSheet(item: $editedAPIAccount) { account in
            ClaudeAPIAccountSheet(controller: controller, account: account)
        }
    }

    private func apiRow(_ account: ClaudeAccount) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "key.fill").font(.title3).foregroundStyle(.secondary).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.alias).font(.headline)
                Text(apiDetail(controller.apiKeyStates[account.id])).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            apiChip(controller.apiKeyStates[account.id])
            Menu {
                Button(String(localized: "Konto bearbeiten …", bundle: .main)) {
                    showsAPISetup = false; controller.notice = nil; editedAPIAccount = account
                }
                Button(String(localized: "Schlüssel entfernen", bundle: .main), role: .destructive) {
                    Task { _ = await controller.removeAPIKey(account.id) }
                }
                Button(String(localized: "Konto entfernen", bundle: .main), role: .destructive) {
                    requestRemoval(removalCandidate(account))
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
                .help(String(localized: "Claude-API-Konto verwalten", bundle: .main))
        }
        .padding(.vertical, 10)
        .overlay(alignment: .bottomLeading) {
            if let notice = controller.notice {
                Text(notice).font(.caption).foregroundStyle(CockpitSignal.actionText)
            }
        }
    }

    /// Quota, reserve and last switch, "Status prüfen" and its result, aligned with the row's text.
    private func checkArea(_ account: ClaudeAccount) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            AccountPlanCapsuleView(facts: .claude(account), accountID: account.id)
            if let facts = AccountStatusChecks.facts(
                account.id, remaining: account.isAPI ? nil : AccountStatusChecks.claudeRemaining(account.id),
                reserve: account.workReservePercent, modelWindows: AccountStatusChecks.claudeModelWindows(account),
            ) {
                Text(facts).font(.caption).foregroundStyle(.secondary)
            }
            AccountCheckRow(key: AccountFeedback.accountKey(account.id), label: account.alias) { check(account) }
        }
        .padding(.leading, 44)
    }

    private func check(_ account: ClaudeAccount) {
        Task {
            await AccountFeedback.shared.run(AccountFeedback.accountKey(account.id)) {
                await AccountStatusChecks.claude(account)
            }
        }
    }

    private func apiChip(_ state: ClaudeAPIKeyState?) -> AccountStatusChip {
        switch state {
        case .stored: .init(text: String(localized: "Schlüssel hinterlegt", bundle: .main), tone: .ok)
        case .missing: .init(text: String(localized: "Schlüssel fehlt", bundle: .main), tone: .attention)
        case .unavailable: .init(
                text: String(localized: "Schlüsselbund nicht verfügbar", bundle: .main),
                tone: .problem,
            )
        case nil: .init(text: String(localized: "Wird geprüft", bundle: .main), tone: .neutral)
        }
    }

    private func apiDetail(_ state: ClaudeAPIKeyState?) -> String {
        switch state {
        case .stored: String(localized: "Schlüssel gespeichert · API-Zugang und Guthaben nicht geprüft", bundle: .main)
        case .missing: String(localized: "API-Schlüssel fehlt", bundle: .main)
        case .unavailable: String(localized: "Schlüsselbund nicht verfügbar", bundle: .main)
        case nil: String(localized: "Status wird geprüft …", bundle: .main)
        }
    }

    private func row(_ account: ClaudeAccount) -> some View {
        let login = controller.loginState(account.id)
        let usable = login?.isUsable == true
        return HStack(spacing: 12) {
            Image(systemName: usable ? "checkmark.circle.fill" : "person.crop.circle.badge.exclamationmark")
                .font(.title3).foregroundStyle((usable ? CockpitSignal.Role.done : .working).text)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.alias).font(.headline)
                Text(detail(controller.statuses[account.id], login: login)).font(.callout).foregroundStyle(.secondary)
                Text(account.isolated
                    ? String(localized: "Eigener Claude-Konfigurationsordner", bundle: .main)
                    : String(localized: "Bestehende lokale Claude-Code-Anmeldung", bundle: .main))
                    .font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            chip(login)
            if controller.signingIn == account.id {
                AccountBusyIndicator()
                Text(String(localized: "Anmeldung im Browser …", bundle: .main)).font(.caption)
            } else if login.map({ !$0.isUsable || $0.expiresSoon }) ?? true {
                Button(String(localized: "Anmelden", bundle: .main)) {
                    Task {
                        await controller.signIn(account.id)
                        await AccountFeedback.shared.run(AccountFeedback.accountKey(account.id)) {
                            await AccountStatusChecks.claude(account)
                        }
                    }
                }
            }
            if !account.isAPI {
                Button(role: .destructive) { requestRemoval(removalCandidate(account)) } label: {
                    Image(systemName: "trash").foregroundStyle(CockpitSignal.actionText)
                }
                .buttonStyle(CockpitIconButtonStyle())
                .help(account.isolated
                    ? String(localized: "Claude-Account entfernen", bundle: .main)
                    : String(localized: "Aus der Liste entfernen; ~/.claude bleibt unverändert", bundle: .main))
            }
        }
        .padding(.vertical, 10)
    }

    /// Card and switch read the same login state: an expired or unreadable login never shows "Angemeldet" (TC#98).
    private func chip(_ login: ClaudeLoginState?) -> AccountStatusChip {
        switch login {
        case .signedIn?: .init(text: String(localized: "Angemeldet", bundle: .main), tone: .ok)
        case .expiringSoon?: .init(text: String(localized: "Läuft bald ab", bundle: .main), tone: .attention)
        case .expired?: .init(text: String(localized: "Anmeldung abgelaufen", bundle: .main), tone: .problem)
        case .signedOut?: .init(text: String(localized: "Nicht angemeldet", bundle: .main), tone: .attention)
        case .unreadable?: .init(text: String(localized: "Status nicht lesbar", bundle: .main), tone: .problem)
        case nil: .init(text: String(localized: "Wird geprüft", bundle: .main), tone: .neutral)
        }
    }

    private func detail(_ status: ClaudeAuthStatus?, login: ClaudeLoginState?) -> String {
        switch login {
        case nil: String(localized: "Status wird geprüft …", bundle: .main)
        case .unreadable?: String(localized: "Login-Status nicht lesbar – Status prüfen", bundle: .main)
        case .signedOut?: String(localized: "Nicht angemeldet", bundle: .main)
        case .expired?: String(localized: "Anmeldung abgelaufen – Anmelden", bundle: .main)
        case let .expiringSoon(end)?:
            ([status?.email, AccountStatusChecks.expiryText(end)].compactMap(\.self)).joined(separator: " · ")
        case .signedIn?:
            [status?.email, status?.subscriptionType].compactMap(\.self).joined(separator: " · ")
        }
    }
}
