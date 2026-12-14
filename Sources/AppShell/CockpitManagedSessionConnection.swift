import CoreDomain
import SessionFeature

extension CockpitRootView {
    /// The existing stop/reconnect sequence, awaitable by an explicitly authorized owner.
    func connectManagedSession(
        _ session: WorkspaceSession,
        reviewedPermissions: SessionPermissionConfiguration? = nil,
        selecting: Bool = true,
        authorize: (@MainActor () async throws -> Void)? = nil,
    ) async throws {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try await authorize?()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        // Attaching the thread starts its process again: the saving mode's effect check applies here
        // like at every other start (ADR 0057 point 4).
        try await requireSessionStartSpendingAllowed(session, reason: "connect")
        // Stop the actual local CLI before attaching this same thread to the managed runtime.
        if let running = runtimeStore.runtime(for: session.id), running.lifecycle.isRunning {
            try await running.lifecycle.stop()
        }
        try await authorize?()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        let launch = try await managedLaunch(
            for: session, selecting: selecting, reviewedPermissions: reviewedPermissions,
        )
        try await authorize?()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        let replacement = session.replacing(with: launch)
        guard let runtime = runtimeStore.runtime(for: session.id) ?? runtimeStore.materialize(session) else {
            throw SessionCommandUIError.runtimeUnavailable
        }
        try await runtime.replaceDescriptor(replacement, configuration: launch.plan.configuration)
        replaceWorkspaceSession(replacement)
        guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
    }
}
