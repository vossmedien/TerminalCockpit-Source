import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    func updateControlledCoordinatorPermissions(
        account: AccountID, thread: String?, permissions: SessionPermissionConfiguration,
        permit: CockpitGlobalStopPermit, isManualConfiguration: Bool,
    ) async throws {
        guard let controller = orchestration, let connector = orchestrationConnector else {
            throw OrchestrationError.unavailable
        }
        let settings = controller.state.settings
        let authorize: @Sendable () async throws -> Void = { @MainActor in
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            guard orchestration === controller, controller.state.settings == settings,
                  isManualConfiguration || settings.mode == .steer else { throw OrchestrationError.stale }
        }
        try await authorize()
        if let thread {
            try await connector.updateCoordinatorPermissions(
                accountID: account, threadID: thread, to: permissions, authorize: authorize,
            )
        }
        try await authorize()
        try await connector.configureCoordinatorPermissions(
            accountID: account, to: permissions, authorize: authorize,
        )
        try await authorize()
    }
}
