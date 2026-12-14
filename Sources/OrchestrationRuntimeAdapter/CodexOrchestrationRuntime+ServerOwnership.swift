import CodexRuntime
import CoreDomain
import OrchestrationFeature

extension CodexOrchestrationRuntime {
    /// Called inside the already registered shared startup task. Read-only mode selection
    /// cannot leave a reentrancy window for two independent connection startups.
    func ownedServer(
        for accountID: AccountID,
        profile: CodexOrchestrationProfile,
    ) async throws -> CodexManagedAppServer {
        let generation = lifecycleGeneration
        if let owned = ownedServers[accountID] {
            guard owned.profile == profile else { throw OrchestrationError.permissionChanged }
            guard await !owned.server.hasUnresolvedLocalSpawn else { throw CodexManagedServerError.startUnconfirmed }
            let running = await owned.server.isRunning
            try Task.checkCancellation()
            guard !isShutDown, lifecycleGeneration == generation else { throw OrchestrationError.unavailable }
            let pendingStart = await owned.server.hasPendingLocalSpawn
            try Task.checkCancellation()
            guard !isShutDown, lifecycleGeneration == generation else { throw OrchestrationError.unavailable }
            if running || pendingStart {
                return owned.server
            }
            // A dead generation cannot carry yesterday's preference into a fresh process.
            // Release only our controller; retained discovery below still checks the host/receipt.
            await owned.server.release()
            try Task.checkCancellation()
            guard !isShutDown, lifecycleGeneration == generation else { throw OrchestrationError.unavailable }
            ownedServers[accountID] = nil
        }
        let server: CodexManagedAppServer = if let scope = persistenceScope, let host = persistentServerHost {
            try await CodexSessionServerPolicy.prepare(
                executable: profile.executableURL, profile: profile.profile, scope: scope, host: host,
                persistNewProcess: persistNewSessionServer,
                localSpawnCallbacks: localSpawnCallbacks(for: accountID),
                persistentHostStartAdmission: persistentHostStartAdmission(for: accountID),
            )
        } else {
            CodexManagedAppServer(
                executableURL: profile.executableURL, profile: profile.profile,
                localSpawnCallbacks: localSpawnCallbacks(for: accountID),
                persistentHostStartAdmission: persistentHostStartAdmission(for: accountID),
            )
        }
        try Task.checkCancellation()
        guard !isShutDown, lifecycleGeneration == generation else { throw OrchestrationError.unavailable }
        ownedServers[accountID] = OrchestrationOwnedServer(profile: profile, server: server)
        return server
    }
}
