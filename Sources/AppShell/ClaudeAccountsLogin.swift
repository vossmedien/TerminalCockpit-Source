import AutomationDomain
import ClaudeCLIAdapter
import CoreDomain
import Foundation
import InboxFeature

/// TC#98: card, runtime switch and `cockpit_accounts` read one login state per subscription.
extension ClaudeAccountsController {
    func refreshStatuses() async {
        for account in accounts {
            await refreshStatus(account.id)
        }
    }

    /// The subscription login as card, runtime switch and `cockpit_accounts` read it; nil while unchecked.
    func loginState(_ id: AccountID, now: Date = Date()) -> ClaudeLoginState? {
        if unreadable.contains(id) {
            return .unreadable
        }
        return statuses[id].map { ClaudeLoginState($0, now: now) }
    }

    /// Why `cockpit_accounts` and the runtime switch refuse a subscription; nil when its login is usable or unchecked.
    func loginUnusableReason(_ id: AccountID, now: Date = Date()) -> String? {
        guard account(id)?.isAPI == false else { return nil }
        return loginState(id, now: now).flatMap(Self.unusableReason)
    }

    nonisolated static func unusableReason(_ state: ClaudeLoginState) -> String? {
        switch state {
        case .signedIn, .expiringSoon: nil
        case .expired: "Anmeldung abgelaufen – Accounts › Anmelden"
        case .signedOut: "Nicht angemeldet – Accounts › Anmelden"
        case .unreadable: "Login-Status nicht lesbar – Accounts › Status prüfen"
        }
    }
}

/// TC#98: a subscription login ends for good about 30 days after the sign-in. Three days ahead the card warns,
/// and the inbox gets one entry per account and login end; a new sign-in has a new end and warns again.
extension ClaudeAccountsController {
    static let expiryWarningsKey = "cockpit.claude.login-expiry-warnings"

    /// Reads every subscription's login and posts the due warnings; hourly from the catalog refresh loop.
    func refreshLoginsAndWarn(inbox projection: CockpitInboxProjection?, now: Date = Date()) async {
        await refreshStatuses()
        guard let projection else { return }
        let inbox = projection.persistence
        var warned = Set(defaults.stringArray(forKey: Self.expiryWarningsKey) ?? []), posted = false
        for (account, end) in dueExpiryWarnings(now: now) {
            let id = Self.expiryWarningID(account.id, end)
            guard !warned.contains(id) else { continue }
            do {
                if try await inbox.inboxItem(id: id) == nil {
                    let event = Self.expiryWarning(account, end: end, id: id, now: now)
                    try await inbox.upsertInboxEvent(event, expectedRevision: nil)
                    posted = true
                }
                warned.insert(id)
            } catch {
                continue // the next hourly pass tries again
            }
        }
        // A login end long past is never warned again; its marker goes.
        let kept = warned.filter { marker in
            marker.split(separator: "|").last.flatMap { Double($0) }
                .map { now.timeIntervalSince1970 - $0 < 60 * 24 * 60 * 60 } ?? false
        }
        defaults.set(Array(kept).sorted(), forKey: Self.expiryWarningsKey)
        if posted {
            projection.invalidate() // the next pass reads the store again instead of skipping an unchanged input
        }
    }

    func dueExpiryWarnings(now: Date) -> [(ClaudeAccount, Date)] {
        accounts.compactMap { account in
            guard !account.isAPI, case let .expiringSoon(end)? = loginState(account.id, now: now) else { return nil }
            return (account, end)
        }
    }

    nonisolated static func expiryWarningID(_ id: AccountID, _ end: Date) -> String {
        "claude-login-expiry|\(id.rawValue.uuidString.lowercased())|\(Int(end.timeIntervalSince1970))"
    }

    nonisolated static func expiryWarning(_ account: ClaudeAccount, end: Date, id: String, now: Date) -> InboxEvent {
        let time = end.formatted(date: .abbreviated, time: .shortened)
        return InboxEvent(
            id: id, kind: .failure, status: .failed,
            title: String(localized: "Claude-Anmeldung läuft bald ab: \(account.alias)", bundle: .main),
            body: String(
                localized: "Die Anmeldung endet am \(time). Accounts › Anmelden erneuert sie.", bundle: .main,
            ),
            source: .init(label: account.alias, accountID: account.id), createdAt: now,
        )
    }
}
