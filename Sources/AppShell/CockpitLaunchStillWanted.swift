import Foundation

extension CockpitRootView {
    /// A launch check that fails ends the start as a cancellation; its reason only appears here.
    static func launchStillWanted(_ authorize: (@MainActor () throws -> Void)?, kind: String) -> Bool {
        do {
            try authorize?()
            return true
        } catch {
            CockpitOrchestrationLog.logger.notice(
                "\(kind, privacy: .public) start no longer wanted: \(String(describing: error), privacy: .public)",
            )
            return false
        }
    }
}
