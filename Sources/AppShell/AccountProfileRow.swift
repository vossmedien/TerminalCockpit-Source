import AccountFeature
import CockpitInboxFeature
import CodexAPI
import DesignSystem
import Foundation
import PersistenceAPI
import ReleaseChannelFeature
import SwiftUI

struct AccountProfileRow: View {
    let account: ManagedAccountProfile
    /// "Status prüfen": the sign-in and a forced quota read, with progress and result in this card.
    let refresh: () -> Void
    /// Quota, reserve and last automatic switch of this account; nil when nothing is known yet.
    var facts: String?
    let browserLogin: () -> Void
    let deviceLogin: () -> Void
    let systemCheck: () -> Void
    let rename: () -> Void
    let logout: () -> Void
    let remove: () -> Void
    @State private var confirmsLocalLogin: (() -> Void)?

    var body: some View {
        rowContent
            .confirmationDialog(
                String(localized: "Anmeldung des lokalen Codex-Homes ändern?", bundle: .main),
                isPresented: Binding(get: { confirmsLocalLogin != nil }, set: {
                    if !$0 {
                        confirmsLocalLogin = nil
                    }
                }),
            ) {
                Button(String(localized: "Neu anmelden", bundle: .main)) {
                    let login = confirmsLocalLogin
                    confirmsLocalLogin = nil
                    login?()
                }
            } message: {
                Text(String(
                    localized: """
                    Betrifft alle Codex-CLIs mit ~/.codex. Laufende Sessions behalten Thread und Goal \
                    und nutzen den neuen Account nach ihrem Neustart.
                    """,
                    bundle: .main,
                ))
            }
    }

    private func confirmedLogin(_ login: @escaping () -> Void) {
        if account.homeKind == .existingLocal {
            confirmsLocalLogin = login
        } else {
            login()
        }
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            summary
            VStack(alignment: .leading, spacing: 6) {
                AccountPlanCapsuleView(
                    facts: .codex(account, usage: AccountPlanFacts.usage(account.id)), accountID: account.id,
                )
                if let facts {
                    Text(facts).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("accounts.card.facts")
                }
                AccountCheckRow(key: AccountFeedback.accountKey(account.id), label: account.alias, check: refresh)
            }
            .padding(.leading, 40)
        }
    }

    private var summary: some View {
        HStack(spacing: 12) {
            Image(systemName: statusSymbol)
                .font(.title2)
                .frame(width: 28)
                .foregroundStyle(statusColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(account.alias).font(.headline)
                Text(statusText).font(.caption).foregroundStyle(.secondary)
                Label(homeDescription, systemImage: account.homeKind == .existingLocal ? "link" : "lock.fill")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(account.alias)
            .accessibilityValue(String(
                localized: "\(statusText). \(homeDescription)",
                bundle: .main,
            ))
            Spacer()
            AccountStatusChip(text: chipText, tone: chipTone)
            if offersRecoverySystemCheck {
                Button(
                    String(localized: "Systemcheck", bundle: .main),
                    systemImage: "stethoscope",
                    action: systemCheck,
                )
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .help(String(localized: "Codex-Systemcheck für dieses Profil", bundle: .main))
                .accessibilityLabel(String(
                    localized: "Codex-Systemcheck für \(account.alias)",
                    bundle: .main,
                ))
                .accessibilityHint(String(
                    localized: "Öffnet den Systemcheck, ohne ihn automatisch zu starten.",
                    bundle: .main,
                ))
            }
            Menu("Accountaktionen", systemImage: "ellipsis.circle") {
                Button(
                    String(localized: "Status prüfen", bundle: .main),
                    systemImage: "arrow.clockwise",
                    action: refresh,
                )
                Button(
                    String(localized: "Codex-Systemcheck …", bundle: .main),
                    systemImage: "stethoscope",
                    action: systemCheck,
                )
                Divider()
                Button("Im Browser anmelden", systemImage: "safari") { confirmedLogin(browserLogin) }
                    .disabled(account.status == .providerManaged)
                Button(
                    String(localized: "Mit Gerätecode anmelden", bundle: .main),
                    systemImage: "number",
                ) { confirmedLogin(deviceLogin) }
                    .disabled(account.status == .providerManaged)
                Divider()
                Button(String(localized: "Alias ändern", bundle: .main), systemImage: "pencil", action: rename)
                Button("Abmelden", systemImage: "rectangle.portrait.and.arrow.right", action: logout)
                    .disabled(account.status == .providerManaged || account.homeKind == .existingLocal)
                Button(
                    account.homeKind == .existingLocal
                        ? String(localized: "Verbindung entfernen", bundle: .main)
                        : String(localized: "Profil entfernen", bundle: .main),
                    systemImage: "trash",
                    role: .destructive,
                    action: remove,
                )
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel(String(
                localized: "Accountaktionen für \(account.alias)",
                bundle: .main,
            ))
        }
        .accessibilityElement(children: .contain)
    }

    private var statusText: String {
        switch account.status {
        case let .signedIn(identity):
            [identity.email, identity.plan].compactMap(\.self).joined(separator: " · ")
        case .providerManaged:
            String(localized: "Anbieterzugang eingerichtet", bundle: .main)
        case let .reauthenticationRequired(message), let .unavailable(message): message
        }
    }

    private var chipText: String {
        switch account.status {
        case .signedIn: String(localized: "Angemeldet", bundle: .main)
        case .providerManaged: String(localized: "API-Zugang", bundle: .main)
        case .reauthenticationRequired: String(localized: "Anmeldung nötig", bundle: .main)
        case .unavailable: String(localized: "Nicht erreichbar", bundle: .main)
        }
    }

    private var chipTone: AccountStatusChip.Tone {
        switch account.status {
        case .signedIn: .ok
        case .providerManaged: .neutral
        case .reauthenticationRequired: .attention
        case .unavailable: .problem
        }
    }

    private var homeDescription: String {
        account.homeKind == .existingLocal
            ? String(localized: "Bestehendes lokales Codex-Home", bundle: .main)
            : String(localized: "Isoliertes Codex-Home · Profil \(account.shortProfileIdentifier)", bundle: .main)
    }

    private var statusSymbol: String {
        switch account.status {
        case .signedIn: "checkmark.circle.fill"
        case .providerManaged: "network"
        case .reauthenticationRequired: "person.crop.circle.badge.exclamationmark"
        case .unavailable: "exclamationmark.triangle.fill"
        }
    }

    private var statusColor: Color {
        switch account.status {
        case .signedIn: CockpitSignal.doneText
        case .providerManaged: CockpitSignal.secondary
        case .reauthenticationRequired: CockpitSignal.workingText
        case .unavailable: CockpitSignal.secondary
        }
    }

    private var offersRecoverySystemCheck: Bool {
        switch account.status {
        case .signedIn, .providerManaged: false
        case .reauthenticationRequired, .unavailable: true
        }
    }
}
