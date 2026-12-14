import CoreDomain
import Foundation
import OpenCodeAdapter

/// The runtime-429 fallback inside OpenCode (user rule 1.11.2026, ADR 0057 point 8): the free model
/// hit its limit, so the account goes on with the Go model of the same provider family. That route is
/// the account's next startable one and it is decided by the same startability rule as every other
/// limit switch — never by a second rule, never by another provider.
extension CockpitRootView {
    /// The tile's own account continued on the Go model, or nil when the free model is not limited or
    /// the catalog does not offer that route. The caller still runs `limitSwitchCanStart` on it.
    func openCodeSameAccountRoute(_ session: WorkspaceSession) -> CockpitLimitSwitch.Choice? {
        guard session.isOpenCodeSession,
              CockpitOpenCodeTurnLimit.isLimited(session),
              session.model == OpenCodeWorkerRouting.freeModel else { return nil }
        let offered = Self.candidateModels(modelCatalogController.state(for: session.accountID))
        guard let goal = offered.first(where: { $0.id == OpenCodeWorkerRouting.goModel }),
              goal.efforts.contains(OpenCodeSessionSupport.effort) else { return nil }
        return .init(
            provider: RuntimeProviderID.openCode.rawValue, accountID: session.accountID,
            alias: session.account, model: OpenCodeWorkerRouting.goModel,
            effort: OpenCodeSessionSupport.effort,
        )
    }

    /// True when the switch only changes the model of the same native conversation: nothing is handed
    /// over, so no package is typed and acceptance reads the unchanged thread instead of a marker.
    nonisolated static func continuesSameConversation(
        source: WorkspaceSession, target: SessionRuntimeTarget,
    ) -> Bool {
        source.isOpenCodeSession && target.provider == .openCode && target.accountID == source.accountID
            && source.threadID != nil && target.model != source.model
    }
}
