import ClaudeCLIAdapter
import CoreDomain
import Foundation

enum CockpitAccountUsability {
    static let key = "cockpit.account-subscription-refusals"

    /// When the account's subscription was last refused by a process that ran on it; nil after a newer answer
    /// there or past the lifetime.
    static func refusedAt(_ account: AccountID, now: Date = Date(), defaults: UserDefaults = .cockpit) -> Date? {
        CockpitAccountCreditRefusals.refusedAt(account, now: now, defaults: defaults, key: key)
    }

    /// The reads of one activity pass, each taken while its tile was bound to `target.accountID`; any billing.
    static func observe(
        _ reads: [(ClaudeActivityMonitor.Target, ClaudeTranscript)], defaults: UserDefaults = .cockpit,
    ) {
        for (target, transcript) in reads {
            guard let account = target.accountID else { continue }
            // Without the process's start a resumed transcript's old refusal could be pinned on the new account.
            CockpitAccountCreditRefusals.observe(
                account: account, refusedAt: target.processStart == nil ? nil : transcript.subscriptionRefusal?.at,
                workedAt: transcript.lastWorkAt, since: target.processStart, defaults: defaults, key: key,
            )
        }
    }
}

extension CockpitRootView {
    /// The short reason `accountOutOfCredit` gives for an account whose subscription Claude Code may not use.
    func accountSubscriptionRefusal(_ account: AccountID) -> String? {
        CockpitAccountUsability.refusedAt(account) == nil ? nil
            : String(localized: "Abo gesperrt (Zahlung überfällig).", bundle: .main)
    }

    /// What `cockpit_accounts` says of such an account.
    func accountSubscriptionUnusableReason(_ account: AccountID) -> String? {
        CockpitAccountUsability.refusedAt(account).map {
            "Abo gesperrt: Claude Code lehnt seit \($0.ISO8601Format()) jeden Turn ab, meist wegen überfälliger "
                + "Zahlung. Keine neuen Aufträge, bis dort wieder ein Turn gelingt."
        }
    }

    func limitSwitchSubscriptionBlocked(_ session: WorkspaceSession) -> Bool {
        session.isClaudeSession && CockpitAccountUsability.refusedAt(session.accountID) != nil
    }
}
