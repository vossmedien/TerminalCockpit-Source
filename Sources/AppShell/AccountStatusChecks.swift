import AccountFeature
import AccountRuntimeAdapter
import AntigravityAdapter
import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature
import UsageFeature

/// "Status prüfen" for subscription and provider accounts and the facts line every card shows:
/// remaining quota, a holding reserve and the last automatic switch.
@MainActor
enum AccountStatusChecks {
    /// Codex, DeepSeek and xAI profiles: the sign-in as the CLI reports it, then a forced quota read.
    static func codex(
        _ id: AccountID, controller: AccountManagementController,
    ) async -> AccountFeedbackResult {
        let account = await controller.checkStatus(id: id)
        let usage = await CockpitUsageBridge.shared.controller?.refreshAccount(id)
        switch account?.status {
        case nil:
            return .failure(
                String(localized: "Profil nicht verfügbar.", bundle: .main),
                next: String(localized: "Fenster schließen und erneut öffnen.", bundle: .main),
            )
        case .providerManaged?:
            return .usage(usage, invalidNext: String(
                localized: "API-Schlüssel beim Anbieter prüfen und das Profil neu einrichten.", bundle: .main,
            ))
        case let .reauthenticationRequired(message)?:
            return .failure(
                String(localized: "Anmeldung nötig: \(message)", bundle: .main),
                next: String(localized: "Accountaktionen › Im Browser anmelden.", bundle: .main),
            )
        case let .unavailable(message)?:
            return .failure(
                String(localized: "Nicht erreichbar: \(message)", bundle: .main),
                next: String(localized: "Codex-Systemcheck öffnen.", bundle: .main),
            )
        case .signedIn?:
            return signedIn(usage)
        }
    }

    /// Claude subscriptions read `claude auth status`; API accounts ask Anthropic with the stored key.
    static func claude(_ account: ClaudeAccount) async -> AccountFeedbackResult {
        let controller = ClaudeAccountsController.shared
        await controller.refreshStatus(account.id)
        if account.isAPI {
            guard let keychain = controller.apiKeychain else {
                return .init(kind: .warning, text: String(localized: "Hinterlegt; online nicht prüfbar", bundle: .main))
            }
            let id = account.id, workspace = account.workspaceID
            return await .bounded { try await keychain.onlineStatus(accountID: id, workspaceID: workspace) }
        }
        return claudeLogin(account, state: controller.loginState(account.id))
    }

    static func antigravity(_ account: AntigravityAccount) async -> AccountFeedbackResult {
        let controller = AntigravityAccountsController.shared
        await controller.refreshStatus(account.id)
        _ = await CockpitUsageBridge.shared.controller?.refreshAccount(account.id)
        switch controller.authStates[account.id] {
        case let .signedIn(report)?:
            var parts = [String(localized: "Angemeldet", bundle: .main)]
            if let fiveHour = report.geminiFiveHour {
                parts.append(String(
                    localized: "Kontingent \(UsageQuota.wholePercent(fiveHour.remainingPercent)) % frei",
                    bundle: .main,
                ))
            }
            return .success(parts.joined(separator: " · "))
        case .signedOut?:
            return .failure(
                String(localized: "Nicht angemeldet.", bundle: .main),
                next: String(localized: "Im Terminal `agy` ausführen und anmelden.", bundle: .main),
            )
        case .cliMissing?:
            return .failure(
                String(localized: "Antigravity CLI (agy) nicht gefunden.", bundle: .main),
                next: String(localized: "Antigravity CLI installieren (`agy`).", bundle: .main),
            )
        case let .unreadable(reason)?:
            return .failure(reason, next: String(localized: "Erneut prüfen.", bundle: .main))
        case nil:
            return .failure(
                String(localized: "Login-Status nicht lesbar.", bundle: .main),
                next: String(localized: "Erneut prüfen.", bundle: .main),
            )
        }
    }

    /// The card's line for a subscription login, from the shared login state (TC#98).
    static func claudeLogin(
        _ account: ClaudeAccount, state: ClaudeLoginState?, now: Date = Date(),
    ) -> AccountFeedbackResult {
        switch state {
        case nil, .unreadable?:
            .failure(
                String(localized: "Login-Status nicht lesbar.", bundle: .main),
                next: String(localized: "Erneut prüfen; sonst „Anmelden“.", bundle: .main),
            )
        case .expired?:
            .failure(
                String(localized: "Anmeldung abgelaufen.", bundle: .main),
                next: String(localized: "„Anmelden“ wählen.", bundle: .main),
            )
        case .signedOut?:
            .failure(
                String(localized: "Nicht angemeldet.", bundle: .main),
                next: String(localized: "„Anmelden“ wählen.", bundle: .main),
            )
        case let .expiringSoon(end)?:
            .init(
                kind: .warning, text: (signedInParts(account, now: now) + [expiryText(end)]).joined(separator: " · "),
                nextStep: String(localized: "Vor Ablauf „Anmelden“ wählen.", bundle: .main),
            )
        case .signedIn?:
            .success(signedInParts(account, now: now).joined(separator: " · "))
        }
    }

    static func expiryText(_ end: Date) -> String {
        let time = end.formatted(date: .abbreviated, time: .shortened)
        return String(localized: "Anmeldung läuft am \(time) ab", bundle: .main)
    }

    private static func signedInParts(_ account: ClaudeAccount, now: Date) -> [String] {
        let quota = claudeRemaining(account.id).map {
            String(localized: "Kontingent \(UsageQuota.wholePercent($0)) % frei", bundle: .main)
        }
        let models = claudeModelWindows(account, now: now).map { UsageModelWindows.text($0) }
        return [String(localized: "Angemeldet", bundle: .main)] + [quota].compactMap(\.self) + models
    }

    private static func signedIn(_ usage: AccountUsageState?) -> AccountFeedbackResult {
        let signedIn = String(localized: "Angemeldet", bundle: .main)
        switch usage {
        case .fresh?, .stale?:
            return .usage(usage, invalidNext: "", valid: signedIn)
        case let .authRequired(message)?:
            return .failure(
                String(localized: "Anmeldung nötig: \(message)", bundle: .main),
                next: String(localized: "Accountaktionen › Im Browser anmelden.", bundle: .main),
            )
        case .unavailable?, .loading?, nil:
            return .init(
                kind: .warning, text: String(localized: "Angemeldet; Kontingent gerade nicht lesbar", bundle: .main),
                nextStep: usage?.recoveryNextAction,
            )
        }
    }

    static func claudeRemaining(_ id: AccountID) -> Double? {
        CockpitQuota.claudeRemaining(
            CockpitUsageBridge.shared.claude[id.rawValue.uuidString], model: "", now: Date(),
        )
    }

    /// The subscription's own model windows still applying, from the same row the sidebar reads.
    static func claudeModelWindows(_ account: ClaudeAccount, now: Date = Date()) -> [LabeledUsageWindow] {
        claudeModelWindows(account, usage: CockpitUsageBridge.shared.claude[account.id.rawValue.uuidString], now: now)
    }

    static func claudeModelWindows(
        _ account: ClaudeAccount, usage: ClaudeUsageSnapshot?, now: Date,
    ) -> [LabeledUsageWindow] {
        guard !account.isAPI else { return [] }
        return UsageModelWindows.applying(
            CockpitUsageBridge.claudeRow(account, usage: usage, observedAt: now).state.snapshot, at: now,
        )
    }

    /// "Kontingent 83 % frei · Woche · <Modell> 2 % frei · Reset 10:00 · Reserve 20 % · Reserve
    /// erreicht, automatische Arbeit pausiert · letzter Wechsel 10:02 von Caeli". Absent facts are
    /// left out; nil when none is known.
    static func facts(
        _ id: AccountID, remaining: Double?, reserve: Int?, modelWindows: [LabeledUsageWindow] = [],
    ) -> String? {
        var parts: [String] = []
        if let remaining {
            parts.append(String(localized: "Kontingent \(UsageQuota.wholePercent(remaining)) % frei", bundle: .main))
        }
        parts += modelWindows.map { UsageModelWindows.text($0) }
        if let reserve {
            parts.append(String(localized: "Reserve \(reserve) %", bundle: .main))
        }
        if CockpitAccountWorkReserve.shared.blocked[id] != nil {
            parts.append(String(localized: "Reserve erreicht, automatische Arbeit pausiert", bundle: .main))
        }
        if let last = AccountSwitchHistory.last(id) {
            let time = last.at.formatted(date: .abbreviated, time: .shortened)
            parts.append(last.toHere
                ? String(localized: "letzter Wechsel \(time) von \(last.other)", bundle: .main)
                : String(localized: "letzter Wechsel \(time) zu \(last.other)", bundle: .main))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The last automatic switch that left or reached an account, for its card.
@MainActor
enum AccountSwitchHistory {
    static let key = "cockpit.accounts.last-switch"

    struct Entry: Codable, Equatable {
        let at: Date
        let toHere: Bool
        let other: String
    }

    static func record(
        from source: AccountID, alias sourceAlias: String, to target: AccountID, alias targetAlias: String,
        at date: Date = Date(), defaults: UserDefaults = .cockpit,
    ) {
        guard source != target else { return }
        var all = load(defaults)
        all[source.rawValue.uuidString] = .init(at: date, toHere: false, other: targetAlias)
        all[target.rawValue.uuidString] = .init(at: date, toHere: true, other: sourceAlias)
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: key)
        }
    }

    static func last(_ id: AccountID, defaults: UserDefaults = .cockpit) -> Entry? {
        load(defaults)[id.rawValue.uuidString]
    }

    private static func load(_ defaults: UserDefaults) -> [String: Entry] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }
}
