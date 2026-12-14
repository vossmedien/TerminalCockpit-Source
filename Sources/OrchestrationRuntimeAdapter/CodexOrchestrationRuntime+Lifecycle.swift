import CodexRuntime
import CoreDomain
import Foundation

extension CodexOrchestrationRuntime {
    public func shutdown() async {
        _ = await endConnections(terminateServers: false)
    }

    /// Called only after the session's terminal closes. App exit uses shutdown instead.
    func terminateSession(accountID: AccountID) async -> Bool {
        // endConnections already stops an owned persistent server and verifies its original
        // process is gone. A second cold stop can race a lagging host PID after its receipt
        // was removed, falsely reporting failure and restoring the closed tile.
        let stoppedOwnedPersistentServer = ownedServers[accountID]?.server.isPersistent == true
        guard await endConnections(terminateServers: true) else { return false }
        if stoppedOwnedPersistentServer {
            return true
        }
        // First cancel/join startup and stop any local server, then discover the retained scope.
        // This remains reachable with new persistence disabled and never calls endpoint().
        guard let scope = persistenceScope, let host = persistentServerHost else { return true }
        do {
            let profile = try await validatedProfile(accountID)
            return await CodexSessionServerPolicy.stopRetained(
                executable: profile.executableURL, profile: profile.profile, scope: scope, host: host,
            )
        } catch { return false }
    }

    /// A failed local stop keeps this runtime as the only owner able to retry its servers.
    func hasServersPendingTermination() -> Bool {
        !ownedServers.isEmpty
    }

    private func endConnections(terminateServers: Bool) async -> Bool {
        guard !isShutDown else {
            return terminateServers ? await endServers(terminate: true) : true
        }
        isShutDown = true
        compaction?.continuation.finish()
        lifecycleGeneration &+= 1
        let active = Array(connections.values)
        let pending = Array(startups.values)
        connections.removeAll()
        observedSubagentParents.removeAll()
        startups.removeAll()
        active.forEach { $0.eventTask?.cancel() }
        pending.forEach { $0.task.cancel() }
        for startup in pending {
            if let seed = try? await startup.task.value {
                _ = await seed.client.stop()
            }
        }
        startupWaiters.removeAll()
        for connection in active {
            _ = await connection.client.stop()
        }
        let ended = await endServers(terminate: terminateServers)
        finishSubscribers()
        return ended
    }

    private func endServers(terminate: Bool) async -> Bool {
        let servers = ownedServers
        var ended = true
        for (accountID, owned) in servers {
            if terminate {
                let stopped = await owned.server.stop()
                ended = stopped && ended
                if stopped {
                    ownedServers[accountID] = nil
                }
            } else {
                await owned.server.release()
                ownedServers[accountID] = nil
            }
        }
        return ended
    }

    private func finishSubscribers() {
        for value in evaluationWaiters.values {
            value.timeout.cancel()
            value.continuation.resume(returning: nil)
        }
        evaluationWaiters.removeAll()
        eventSubscribers.values.forEach { $0.finish() }
        eventSubscribers.removeAll()
    }
}
