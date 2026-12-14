import CoreDomain
import Foundation
import ProjectFeature
import SessionInsightFeature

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
