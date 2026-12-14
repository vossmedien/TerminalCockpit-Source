import CoreDomain
import Foundation
import ProjectFeature
import SessionInsightFeature

/// A delegation is bound to its worker tile, not to one conversation. The Cockpit may replace a tile's
/// account, provider and conversation (limit failover, runtime or account switch, provider handoff);
/// the launch then names a binding the tile showed before, recorded for exactly that tile
/// (`tileShowed`). 165954ca and four website workers (26.10.2026) lost notes and handbacks after an
/// automatic Codex-to-Claude switch because every check compared the launch with the current
/// conversation only. A conversation the tile never showed still never qualifies.
extension CockpitRootView {
    /// The worker tile runs the delegation `launch` started: in its account and conversation, or after
    /// a recorded switch on this same tile.
    static func continuesLaunch(
        _ worker: WorkspaceSession, launch: NativeInstructionReceipt, defaults: UserDefaults = .cockpit,
    ) -> Bool {
        continuesLaunch(
            tile: worker.id, historyAccountID: worker.effectiveHistoryAccountID, threadID: worker.threadID,
            launch: launch, defaults: defaults,
        )
    }

    /// The same for a captured binding (history account and conversation of the worker tile).
    static func continuesLaunch(
        tile: SessionID, historyAccountID: AccountID, threadID: String?, launch: NativeInstructionReceipt,
        defaults: UserDefaults = .cockpit,
    ) -> Bool {
        guard launch.target.sessionID == tile, let launched = launch.observedThreadID else { return false }
        if launch.target.accountID == historyAccountID, launched == threadID {
            return true
        }
        return tileShowed(tile, accountID: launch.target.accountID, threadID: launched, defaults: defaults)
    }

    /// What the session snapshot tells helpers about earlier bindings of a tile, oldest first.
    static func priorBindings(
        of tile: SessionID, defaults: UserDefaults = .cockpit,
    ) -> [SessionInsightEntry.PriorBinding]? {
        var bindings: [SessionInsightEntry.PriorBinding] = []
        if let origin = CockpitProviderOrigins.origin(for: tile, defaults: defaults) {
            bindings.append(.init(
                accountID: origin.accountID.rawValue.uuidString, threadID: origin.threadID,
                reason: String(localized: "Anbieterwechsel durch das Cockpit", bundle: .main),
            ))
        }
        for identity in CockpitTilePredecessors.identities(of: tile, defaults: defaults) {
            let account = identity.accountID.rawValue.uuidString
            bindings.removeAll { $0.accountID == account && $0.threadID == identity.threadID }
            bindings.append(.init(accountID: account, threadID: identity.threadID, reason: identity.reason))
        }
        return bindings.isEmpty ? nil : bindings
    }
}
