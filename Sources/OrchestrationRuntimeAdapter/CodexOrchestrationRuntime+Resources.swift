import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature

extension CodexOrchestrationRuntime: OrchestrationProcessResourceReading {
    public func existingCoordinatorSourceBinding(
        accountID: AccountID, threadID: String,
    ) async -> OrchestrationCoordinatorSourceBinding? {
        guard !threadID.isEmpty, let binding = originalCoordinatorBinding(accountID: accountID),
              binding.threadID == threadID, let connection = connections[accountID],
              let sourceID = Self.coordinatorSourceID(binding.profile),
              coordinatorSourceBindingMatches(binding, server: connection.server) else { return nil }
        let directory = canonical(neutralDirectory.path)
        do {
            try await requireCoordinatorPermissionBinding(binding, authorize: nil)
            guard coordinatorSourceBindingMatches(binding, server: connection.server) else { return nil }
            let observation = await connection.server.observeExistingProcess()
            guard coordinatorSourceBindingMatches(binding, server: connection.server),
                  observation.state == .observed, let identity = observation.identity,
                  observation.runtimeIdentifier == connection.endpoint.runtimeIdentifier else { return nil }
            let stored = try await binding.client.readThread(id: threadID, includeTurns: false).thread
            try await requireCoordinatorPermissionBinding(binding, authorize: nil)
            guard coordinatorSourceBindingMatches(binding, server: connection.server) else { return nil }
            let confirmed = await connection.server.observeExistingProcess()
            guard coordinatorSourceBindingMatches(binding, server: connection.server), observation == confirmed,
                  stored.id == threadID, canonical(stored.cwd) == directory,
                  canonical(neutralDirectory.path) == directory else { return nil }
            return .init(
                sourceID: sourceID, accountID: accountID, threadID: threadID, workingDirectory: directory,
                runtimeIdentifier: observation.runtimeIdentifier, generation: binding.generation,
                process: (identity.processIdentifier, identity.seconds, identity.microseconds),
            )
        } catch { return nil }
    }

    public func existingProcessBindings() async -> OrchestrationProcessBindings {
        guard !isShutDown else { return .init(sourceAvailable: false) }
        let generation = lifecycleGeneration
        let servers = ownedServers
        let contexts = Set(attachedContexts.keys)
        var bindings: [OrchestrationProcessBinding] = []
        for accountID in servers.keys.sorted(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) {
            guard let server = servers[accountID]?.server else { continue }
            let observation = await server.observeExistingProcess()
            let accountContexts = contexts.filter { $0.accountID == accountID }
            bindings.append(Self.resourceBinding(
                accountID: accountID, observation: observation, contexts: accountContexts,
            ))
        }
        let unchanged = !isShutDown && lifecycleGeneration == generation
            && Set(attachedContexts.keys) == contexts && ownedServers.count == servers.count
            && servers.allSatisfy { ownedServers[$0.key]?.server === $0.value.server }
        return .init(
            sourceAvailable: unchanged,
            bindings: unchanged ? bindings : bindings.map(Self.invalidateResourceBinding),
        )
    }
}

private extension CodexOrchestrationRuntime {
    func originalCoordinatorBinding(accountID: AccountID) -> CoordinatorPermissionBinding? {
        guard !isShutDown, let connection = connections[accountID] else { return nil }
        return CoordinatorPermissionBinding(
            accountID: accountID, threadID: evaluationThreads[accountID], client: connection.client,
            profile: connection.profile, generation: lifecycleGeneration,
            selection: coordinatorPermissionSelections[accountID],
        )
    }

    func coordinatorSourceBindingMatches(
        _ binding: CoordinatorPermissionBinding, server: CodexManagedAppServer,
    ) -> Bool {
        guard let current = originalCoordinatorBinding(accountID: binding.accountID),
              let owned = ownedServers[binding.accountID],
              let connection = connections[binding.accountID] else { return false }
        return current.client === binding.client && current.profile == binding.profile
            && current.generation == binding.generation && current.threadID == binding.threadID
            && current.selection == binding.selection && owned.server === server && connection.server === server
            && owned.profile == binding.profile && attachedContexts.isEmpty
    }

    static func coordinatorSourceID(_ profile: CodexOrchestrationProfile) -> UUID? {
        let arguments = profile.profile.extraArguments
        let key = "mcp_servers.terminal_cockpit.env.\(OrchestrationCoordinatorSourceBinding.environmentKey)="
        let values = arguments.indices.compactMap { index -> String? in
            guard arguments[index] == "-c", index + 1 < arguments.endIndex,
                  arguments[index + 1].hasPrefix(key) else { return nil }
            return String(arguments[index + 1].dropFirst(key.count))
        }
        guard values.count == 1,
              let value = try? JSONDecoder().decode(String.self, from: Data(values[0].utf8)) else { return nil }
        return UUID(uuidString: value)
    }

    static func resourceBinding(
        accountID: AccountID, observation: CodexServerProcessObservation,
        contexts: Set<OrchestrationSessionIdentity>,
    ) -> OrchestrationProcessBinding {
        let validContexts = contexts.allSatisfy { $0.runtimeIdentifier == observation.runtimeIdentifier }
        let identity = validContexts ? observation.identity.map {
            OrchestrationObservedProcessIdentity(
                processIdentifier: $0.processIdentifier, seconds: $0.seconds, microseconds: $0.microseconds,
            )
        } : nil
        return .init(
            accountID: accountID, sessionID: nil, contexts: contexts.sorted {
                resourceContextKey($0) < resourceContextKey($1)
            },
            runtimeIdentifier: observation.runtimeIdentifier, revision: observation.revision,
            identity: identity,
            state: validContexts
                ? (.init(rawValue: observation.state.rawValue) ?? .unavailable) : .bindingChanged,
        )
    }

    static func resourceContextKey(_ identity: OrchestrationSessionIdentity) -> String {
        [
            identity.accountID.rawValue.uuidString,
            identity.sessionID.rawValue.uuidString,
            identity.projectID.rawValue.uuidString,
            identity.threadID ?? "",
            identity.runtimeIdentifier,
        ]
        .joined(separator: "/")
    }

    static func invalidateResourceBinding(_ binding: OrchestrationProcessBinding) -> OrchestrationProcessBinding {
        .init(
            accountID: binding.accountID, sessionID: binding.sessionID, contexts: binding.contexts,
            runtimeIdentifier: binding.runtimeIdentifier, revision: binding.revision,
            identity: nil, state: .bindingChanged,
        )
    }
}
