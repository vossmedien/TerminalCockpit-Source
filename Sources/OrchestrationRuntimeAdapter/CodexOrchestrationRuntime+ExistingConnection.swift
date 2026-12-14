import CodexRuntime
import CoreDomain
import OrchestrationFeature

extension CodexOrchestrationRuntime {
    /// Attaches an observer to an existing backend only; uncertainty after restart stays unknown.
    public func existingTerminalConnection(accountID: AccountID) async throws -> OrchestrationTerminalConnection? {
        guard !isShutDown else { return nil }
        let generation = lifecycleGeneration
        if let connection = connections[accountID] {
            let profile = try await validatedProfile(accountID)
            guard connection.profile == profile,
                  await connection.server.isRunning,
                  try await Self.isHealthy(connection.client, profile: profile) else {
                throw OrchestrationError.permissionChanged
            }
            try await revalidateProfile(profile, accountID: accountID, generation: generation)
            guard !isShutDown, lifecycleGeneration == generation,
                  connections[accountID]?.client === connection.client else { throw OrchestrationError.stale }
            return Self.terminalConnection(
                from: connection.endpoint, preservesSessionOnDetach: connection.server.isPersistent,
            )
        }
        guard let scope = persistenceScope, let host = persistentServerHost else { return nil }
        guard startups[accountID] == nil else { throw OrchestrationError.stale }
        let profile = try await validatedProfile(accountID)
        guard !isShutDown, lifecycleGeneration == generation else { throw OrchestrationError.stale }
        let state = await CodexSessionServerPolicy.retainedProcessState(scope: scope) {
            try await host.processIdentifier(for: $0)
        }
        guard case .present = state else { return nil }
        guard sleepClaim == nil else { throw OrchestrationError.unavailable }
        return try await adoptExistingConnection(
            accountID: accountID, profile: profile, scope: scope, host: host, generation: generation,
        )
    }

    private func adoptExistingConnection(
        accountID: AccountID, profile: CodexOrchestrationProfile, scope: String,
        host: any CodexServerProcessHosting, generation: UInt64,
    ) async throws -> OrchestrationTerminalConnection {
        let server = CodexManagedAppServer(
            executableURL: profile.executableURL, profile: profile.profile,
            persistenceScope: scope, host: host,
        )
        var connectedSeed: OrchestrationConnectionSeed?
        do {
            let endpoint = try await server.existingEndpoint()
            let seed = try await Self.reconnectClient(profile: profile, server: server, endpoint: endpoint)
            connectedSeed = seed
            try await revalidateProfile(profile, accountID: accountID, generation: generation)
            guard !isShutDown, sleepClaim == nil, lifecycleGeneration == generation,
                  connections[accountID] == nil, startups[accountID] == nil else {
                await Self.stop(seed, includingServer: false)
                connectedSeed = nil
                throw OrchestrationError.stale
            }
            var connection = OrchestrationConnection(
                profile: profile, server: server, endpoint: endpoint, client: seed.client, eventTask: nil,
            )
            connection.eventTask = Task { [weak self, client = seed.client] in
                await self?.consumeNotifications(accountID: accountID, client: client)
            }
            connections[accountID] = connection
            ownedServers[accountID] = .init(profile: profile, server: server)
            return Self.terminalConnection(from: endpoint)
        } catch {
            if let connectedSeed {
                _ = await connectedSeed.client.stop()
            }
            await server.release()
            throw error
        }
    }

    private static func terminalConnection(
        from endpoint: CodexManagedServerEndpoint, preservesSessionOnDetach: Bool = true,
    ) -> OrchestrationTerminalConnection {
        .init(
            arguments: endpoint.arguments, environment: endpoint.environment,
            runtimeIdentifier: endpoint.runtimeIdentifier, preservesSessionOnDetach: preservesSessionOnDetach,
        )
    }
}
