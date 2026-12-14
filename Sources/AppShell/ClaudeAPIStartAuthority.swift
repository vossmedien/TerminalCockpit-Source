import CoreDomain
import Foundation

/// One authorized automatic start, used at most once: a task (or a `Task {}` it spawns) that inherits it
/// cannot start a second API conversation with it.
@MainActor
final class ClaudeAPIStartToken {
    let account: AccountID
    var used = false

    init(_ account: AccountID) {
        self.account = account
    }
}

/// Who may start a new Claude API conversation (user decisions 27.10.2026): the user in a session they
/// start or switch themselves; an automatic limit switch onto an API member of the session's own enabled
/// switch group, since the user put that account into the group in the account menu; and a delegation
/// that names that API account explicitly (`cockpit_delegate` `account`). Every other new API start
/// (implicit routing by Jev or class, restores, recovery) stays refused.
extension ClaudeAPISessionSupport {
    /// One grant per tile, for exactly the target account: set by the switch or delegation path right
    /// before its start, taken by that one start, revoked when that path ends. Ceiling: a different start of
    /// the same tile onto the same account inside that window would take it; none starts there.
    private(set) static var grantedStarts: [UUID: AccountID] = [:]

    static func grantStart(tile: SessionID, account: AccountID) {
        grantedStarts[tile.rawValue] = account
    }

    static func revokeStart(tile: SessionID, account: AccountID) {
        if grantedStarts[tile.rawValue] == account {
            grantedStarts[tile.rawValue] = nil
        }
    }

    /// Whether this new start is a granted automatic start (the grant is consumed); throws for any
    /// new start without the user's choice or a grant. A resume keeps its binding and needs neither.
    static func admitNewStart(isNew: Bool, manual: Bool, tile: SessionID, account: AccountID) throws -> Bool {
        guard isNew, !manual else { return false }
        guard grantedStarts[tile.rawValue] == account else {
            throw NativeControlError(
                "Claude-API-Konten starten nur, wenn du sie selbst in einer neuen Session wählst. Nichts gestartet.",
            )
        }
        grantedStarts[tile.rawValue] = nil
        return true
    }

    /// Only a start the user made asks: a worker, restore or automatic start has nobody to answer, and a
    /// modal alert there blocked the whole app (MBC delegation ea18fd9d, 17.10.2026 21:57). An automatic
    /// group or delegated start uses the account's bound or configured workspace without asking.
    static func confirmsWorkspace(manual: Bool, automatic: Bool, ask: () -> Bool) -> Bool {
        if manual {
            return ask()
        }
        return automatic
    }

    /// The Claude API account each delegation named explicitly, by delegation ID; set when the request's
    /// named account is bound, cleared when a later binding of that ID names none or another kind, and
    /// taken by the delegation's start: a retry or replay of it is not granted again.
    private(set) static var delegatedAccounts: [String: AccountID] = [:]
    /// The authorized start this task carries: a group switch (`switchForLimit`) or the worker start of
    /// a delegation that named the account (`startWorker`).
    @TaskLocal static var authorizedStart: ClaudeAPIStartToken?

    static func noteDelegation(_ delegation: String, explicit account: AccountID?, isAPI: (AccountID) -> Bool) {
        delegatedAccounts[delegation] = account.flatMap { isAPI($0) ? $0 : nil }
    }

    /// The account a pending start was named, unconsumed, so an approved start keeps it across a restart.
    static func explicitAccount(delegation: String) -> AccountID? {
        delegatedAccounts[delegation]
    }

    /// The named API account, taken once, when the worker of `delegation` still starts on exactly it; a
    /// routed account (Jev, class, substitution of an exhausted one) is never named.
    static func takeExplicitStart(delegation: String, account: AccountID) -> ClaudeAPIStartToken? {
        guard delegatedAccounts[delegation] == account else { return nil }
        delegatedAccounts[delegation] = nil
        return .init(account)
    }

    /// Runs the configuration of one new start on `tile`; only it is granted, when its task carries an
    /// unused authorization for exactly this account.
    static func startingAuthorized<T>(
        tile: SessionID, account: AccountID, _ start: () async throws -> T,
    ) async rethrows -> T {
        guard let token = authorizedStart, token.account == account, !token.used else { return try await start() }
        token.used = true
        grantStart(tile: tile, account: account)
        defer { revokeStart(tile: tile, account: account) }
        return try await start()
    }
}
