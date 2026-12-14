import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// TC#165 (wacht-nbg, 27.11.2026): Claude Code refused a lead's turn with "can't use your Claude subscription,
/// usually because a payment is past due", and nothing followed: `cockpit_accounts` still called the account
/// usable, no switch ran, the sender heard nothing. Such an account is as unusable as one without credit (user
/// decision 27.11.2026): its last refusal is kept per account like a credit refusal (`CockpitAccountCreditRefusals`,
/// same lifetime, cleared by the next real answer there), and `accountOutOfCredit` names it, so selection, the
/// group's still-wanted check, the work admission and `cockpit_accounts` all keep off it.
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

    /// A running Claude tile on such an account: as stuck as one at its limit, so the limit pass moves it within
    /// its switch group, a lead as well (TC#165).
    func limitSwitchSubscriptionBlocked(_ session: WorkspaceSession) -> Bool {
        session.isClaudeSession && CockpitAccountUsability.refusedAt(session.accountID) != nil
    }
}
