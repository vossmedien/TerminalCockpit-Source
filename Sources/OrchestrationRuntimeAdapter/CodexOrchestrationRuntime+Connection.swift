import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature

extension CodexOrchestrationRuntime {
    func connection(for accountID: AccountID) async throws -> OrchestrationConnection {
        guard !isShutDown, sleepClaim == nil else { throw OrchestrationError.unavailable }
        let generation = lifecycleGeneration
        let profile = try await validatedProfile(accountID)
        guard !isShutDown, generation == lifecycleGeneration else { throw CancellationError() }
        if let current = connections[accountID] {
            guard current.profile == profile else { throw OrchestrationError.permissionChanged }
            let healthy = try await Self.isHealthy(current.client, profile: profile)
            try await revalidateProfile(profile, accountID: accountID, generation: generation)
            if healthy {
                guard !isShutDown, generation == lifecycleGeneration,
                      connections[accountID]?.client === current.client
                else { throw CancellationError() }
                return current
            }
            return try await reconnect(
                accountID: accountID,
                profile: profile,
                current: current,
                generation: generation,
            )
        }
        let startup = try startup(
            accountID: accountID,
            profile: profile,
            generation: generation,
            reusing: nil,
        )
        return try await install(startup, accountID: accountID)
    }

    func validatedProfile(_ accountID: AccountID) async throws -> CodexOrchestrationProfile {
        let profile: CodexOrchestrationProfile
        do { profile = try await profileProvider(accountID) }
        catch { throw OrchestrationError.permissionChanged }
        guard profile.accountID == accountID else { throw OrchestrationError.permissionChanged }
        return profile
    }
}

private extension CodexOrchestrationRuntime {
    func reconnect(
        accountID: AccountID,
        profile: CodexOrchestrationProfile,
        current: OrchestrationConnection,
        generation: UInt64,
    ) async throws -> OrchestrationConnection {
        guard connections[accountID]?.client === current.client,
              !isShutDown, generation == lifecycleGeneration
        else { return try await connection(for: accountID) }
        if let startup = startups[accountID] {
            return try await install(startup, accountID: accountID)
        }
        current.eventTask?.cancel()
        observedSubagentParents = observedSubagentParents.filter { $0.key.accountID != accountID }
        _ = await current.client.stop()
        guard !isShutDown, generation == lifecycleGeneration else { throw CancellationError() }
        guard connections[accountID]?.client === current.client else {
            return try await connection(for: accountID)
        }
        let canReuseServer = await current.server.isRunning
        guard !isShutDown, generation == lifecycleGeneration else { throw CancellationError() }
        guard connections[accountID]?.client === current.client else {
            return try await connection(for: accountID)
        }
        if !canReuseServer {
            connections[accountID] = nil
        }
        let startup = try startup(
            accountID: accountID,
            profile: profile,
            generation: generation,
            reusing: canReuseServer ? current : nil,
        )
        return try await install(startup, accountID: accountID)
    }

    func startup(
        accountID: AccountID,
        profile: CodexOrchestrationProfile,
        generation: UInt64,
        reusing connection: OrchestrationConnection?,
    ) throws -> OrchestrationConnectionStartup {
        if let existing = startups[accountID] {
            guard existing.profile == profile, existing.generation == generation else {
                throw OrchestrationError.permissionChanged
            }
            return existing
        }
        let task: Task<OrchestrationConnectionSeed, Error>
        let stopsServerOnFailure: Bool
        if let connection {
            stopsServerOnFailure = false
            task = Task {
                try await Self.reconnectClient(
                    profile: profile,
                    server: connection.server,
                    endpoint: connection.endpoint,
                )
            }
        } else {
            stopsServerOnFailure = true
            task = Task {
                let server = try await self.ownedServer(for: accountID, profile: profile)
                return try await Self.startConnection(profile: profile, server: server)
            }
        }
        let startup = OrchestrationConnectionStartup(
            id: UUID(), generation: generation, profile: profile,
            stopsServerOnFailure: stopsServerOnFailure, task: task,
        )
        startups[accountID] = startup
        return startup
    }

    func install(
        _ startup: OrchestrationConnectionStartup,
        accountID: AccountID,
    ) async throws -> OrchestrationConnection {
        startupWaiters[startup.id, default: 0] += 1
        defer { releaseStartupWaiter(startup.id) }
        let seed: OrchestrationConnectionSeed
        do {
            seed = try await withTaskCancellationHandler {
                try await startup.task.value
            } onCancel: {
                Task { await self.cancelStartupIfUnshared(startup.id, accountID: accountID) }
            }
        } catch {
            if startups[accountID]?.id == startup.id {
                startups[accountID] = nil
            }
            throw error
        }
        if Task.isCancelled {
            await stopCancelledStartup(startup, seed: seed, accountID: accountID)
            throw CancellationError()
        }
        try await revalidateStartupProfile(startup, seed: seed, accountID: accountID)
        if let current = connections[accountID], current.client === seed.client {
            return current
        }
        guard !isShutDown, sleepClaim == nil, startup.generation == lifecycleGeneration,
              startups[accountID]?.id == startup.id
        else {
            await Self.stop(seed, includingServer: startup.stopsServerOnFailure)
            throw CancellationError()
        }
        startups[accountID] = nil
        var record = OrchestrationConnection(
            profile: seed.profile, server: seed.server, endpoint: seed.endpoint,
            client: seed.client, eventTask: nil,
        )
        record.eventTask = Task { [weak self, client = seed.client] in
            await self?.consumeNotifications(accountID: accountID, client: client)
        }
        connections[accountID] = record
        return record
    }

    func stopCancelledStartup(
        _ startup: OrchestrationConnectionStartup, seed: OrchestrationConnectionSeed, accountID: AccountID,
    ) async {
        guard connections[accountID]?.client !== seed.client,
              startupWaiters[startup.id] == 1, startups[accountID]?.id == startup.id else { return }
        startups[accountID] = nil
        await Self.stop(seed, includingServer: startup.stopsServerOnFailure)
    }

    func releaseStartupWaiter(_ id: UUID) {
        guard let count = startupWaiters[id] else { return }
        startupWaiters[id] = count > 1 ? count - 1 : nil
    }

    func cancelStartupIfUnshared(_ id: UUID, accountID: AccountID) {
        guard startupWaiters[id] == 1, let startup = startups[accountID], startup.id == id else { return }
        startup.task.cancel()
    }

    static func startConnection(
        profile: CodexOrchestrationProfile, server: CodexManagedAppServer,
    ) async throws -> OrchestrationConnectionSeed {
        do {
            let endpoint = try await server.endpoint()
            try Task.checkCancellation()
            return try await reconnectClient(profile: profile, server: server, endpoint: endpoint)
        } catch OrchestrationError.permissionChanged {
            // A failed native principal check is not authority to stop this backend.
            throw OrchestrationError.permissionChanged
        } catch {
            await server.release()
            throw error
        }
    }
}

extension CodexOrchestrationRuntime {
    static func reconnectClient(
        profile: CodexOrchestrationProfile,
        server: CodexManagedAppServer,
        endpoint: CodexManagedServerEndpoint,
    ) async throws -> OrchestrationConnectionSeed {
        let client = try await CodexAppServerClient.connectRemote(
            endpoint: endpoint.url,
            bearerToken: endpoint.bearerToken,
            clientInfo: .init(
                name: "terminal-cockpit-orchestration",
                title: "Terminal Cockpit Orchestration",
                version: "1",
            ),
            capabilities: .init(experimentalApi: true),
        )
        do {
            try Task.checkCancellation()
            try await Self.verifyAccount(client, expectedProviderAccountID: profile.expectedProviderAccountID)
            return .init(profile: profile, server: server, endpoint: endpoint, client: client)
        } catch {
            _ = await client.stop()
            throw error
        }
    }

    static func stop(_ seed: OrchestrationConnectionSeed, includingServer: Bool) async {
        _ = await seed.client.stop()
        if includingServer {
            await seed.server.release()
        }
    }
}
