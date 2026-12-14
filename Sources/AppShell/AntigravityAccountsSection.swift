import AntigravityAdapter
import CoreDomain
import DesignSystem
import SwiftUI
import UsageFeature

/// Google AI / Antigravity CLI accounts in the account window (ADR 0072).
struct AntigravityAccountsSection: View {
    let controller = AntigravityAccountsController.shared
    var requestRemoval: (AccountRemovalCandidate) -> Void = { _ in }
    @State private var edited: AntigravityAccount?
    @State private var editedAlias = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(String(localized: "Google AI (Antigravity)", bundle: .main), systemImage: "sparkle")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                .padding(.top, 16).padding(.bottom, 6)
            if controller.accounts.isEmpty {
                Text(String(
                    localized: "Noch kein Google-AI-Konto. Unten „Google AI“ wählen und lokal verbinden oder anlegen.",
                    bundle: .main,
                ))
                .font(.callout).foregroundStyle(.secondary).padding(.vertical, 10)
            }
            ForEach(controller.accounts) { account in
                VStack(alignment: .leading, spacing: 4) {
                    row(account)
                    checkArea(account)
                }
                .accountCard()
                .padding(.bottom, 8)
            }
        }
        .task { await controller.refreshStatuses() }
        .alert(String(localized: "Account umbenennen", bundle: .main), isPresented: renameBinding) {
            TextField("Alias", text: $editedAlias)
            Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { edited = nil }
            Button(String(localized: "Sichern", bundle: .main)) { commitRename() }
        }
    }

    private func row(_ account: AntigravityAccount) -> some View {
        let state = controller.authStates[account.id]
        let signedIn = state?.isSignedIn == true
        return HStack(spacing: 12) {
            Image(systemName: signedIn ? "checkmark.circle.fill" : "person.crop.circle.badge.exclamationmark")
                .font(.title3).foregroundStyle((signedIn ? CockpitSignal.Role.done : .working).text)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.alias).font(.headline)
                Text(detail(state)).font(.callout).foregroundStyle(.secondary)
                Text(account.isolated
                    ? String(localized: "Eigener Antigravity-Profilordner", bundle: .main)
                    : String(localized: "Bestehende lokale Antigravity-Anmeldung (~/.gemini)", bundle: .main))
                    .font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            chip(state)
            Button { beginRename(account) } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(CockpitIconButtonStyle())
            .help(String(localized: "Account umbenennen", bundle: .main))
            Button(role: .destructive) { requestRemoval(removalCandidate(account)) } label: {
                Image(systemName: "trash").foregroundStyle(CockpitSignal.actionText)
            }
            .buttonStyle(CockpitIconButtonStyle())
            .help(account.isolated
                ? String(localized: "Google-AI-Konto entfernen", bundle: .main)
                : String(localized: "Aus der Liste entfernen; ~/.gemini bleibt unverändert", bundle: .main))
        }
        .padding(.vertical, 10)
    }

    private func checkArea(_ account: AntigravityAccount) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            AccountPlanCapsuleView(
                facts: .antigravity(account.id, usage: AccountPlanFacts.usage(account.id)),
                accountID: account.id,
            )
            if let facts = AccountStatusChecks.facts(
                account.id,
                remaining: CockpitAccountWorkReserve.remaining(
                    CockpitUsageBridge.shared.controller?.state(for: account.id),
                ),
                reserve: account.workReservePercent,
            ) {
                Text(facts).font(.caption).foregroundStyle(.secondary)
            }
            AccountCheckRow(key: AccountFeedback.accountKey(account.id), label: account.alias) {
                check(account)
            }
        }
        .padding(.leading, 44)
    }

    private func check(_ account: AntigravityAccount) {
        Task {
            await AccountFeedback.shared.run(AccountFeedback.accountKey(account.id)) {
                await AccountStatusChecks.antigravity(account)
            }
        }
    }

    private func chip(_ state: AntigravityAuthState?) -> AccountStatusChip {
        switch state {
        case .signedIn?: .init(text: String(localized: "Angemeldet", bundle: .main), tone: .ok)
        case .signedOut?: .init(text: String(localized: "Nicht angemeldet", bundle: .main), tone: .attention)
        case .cliMissing?: .init(text: String(localized: "CLI fehlt", bundle: .main), tone: .problem)
        case .unreadable?: .init(text: String(localized: "Status nicht lesbar", bundle: .main), tone: .problem)
        case nil: .init(text: String(localized: "Wird geprüft", bundle: .main), tone: .neutral)
        }
    }

    private func detail(_ state: AntigravityAuthState?) -> String {
        switch state {
        case nil:
            return String(localized: "Status wird geprüft …", bundle: .main)
        case .cliMissing?:
            return String(localized: "Antigravity CLI (agy) nicht gefunden", bundle: .main)
        case .signedOut?:
            return String(localized: "Nicht angemeldet – im Terminal mit „agy“ anmelden", bundle: .main)
        case let .unreadable(reason)?:
            return reason
        case let .signedIn(report)?:
            var parts = [String(localized: "Angemeldet", bundle: .main)]
            if let fiveHour = report.geminiFiveHour {
                parts.append(String(
                    localized: "Gemini 5 h: \(UsageQuota.wholePercent(fiveHour.remainingPercent)) % frei",
                    bundle: .main,
                ))
            }
            if let weekly = report.geminiWeekly {
                parts.append(String(
                    localized: "Woche: \(UsageQuota.wholePercent(weekly.remainingPercent)) % frei",
                    bundle: .main,
                ))
            }
            return parts.joined(separator: " · ")
        }
    }

    private func removalCandidate(_ account: AntigravityAccount) -> AccountRemovalCandidate {
        let message = account.isolated
            ? String(localized: "Nur der Listeneintrag wird entfernt; der Profilordner bleibt bestehen.", bundle: .main)
            : String(
                localized: "Nur die Cockpit-Verbindung wird entfernt; ~/.gemini bleibt unverändert.",
                bundle: .main,
            )
        return AccountRemovalCandidate(
            id: account.id,
            alias: account.alias,
            provider: .antigravity,
            detail: message,
            removeTitle: String(localized: "Aus der Liste entfernen", bundle: .main),
            remove: {
                controller.remove(account.id)
            },
        )
    }

    private var renameBinding: Binding<Bool> {
        Binding(get: { edited != nil }, set: {
            if !$0 {
                edited = nil
            }
        })
    }

    private func beginRename(_ account: AntigravityAccount) {
        edited = account
        editedAlias = account.alias
    }

    private func commitRename() {
        guard let account = edited else { return }
        edited = nil
        controller.rename(account.id, to: editedAlias)
    }
}
