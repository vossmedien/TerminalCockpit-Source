import CoreDomain
import Foundation
import OrchestrationFeature

extension IsolatedOrchestrationRuntime: OrchestrationProcessResourceReading {
    public func existingCoordinatorSourceBinding(
        accountID: AccountID, threadID: String,
    ) async -> OrchestrationCoordinatorSourceBinding? {
        guard !stopped else { return nil }
        let original = coordinator
        let binding = await original.existingCoordinatorSourceBinding(accountID: accountID, threadID: threadID)
        guard !stopped, coordinator === original else { return nil }
        return binding
    }

    public func existingProcessBindings() async -> OrchestrationProcessBindings {
        guard !stopped else { return .init(sourceAvailable: false) }
        let active = sessions
        let coordinatorObservation = await coordinator.existingProcessBindings()
        var sourceAvailable = coordinatorObservation.sourceAvailable
        var bindings = coordinatorObservation.bindings
        let keys = active.keys.sorted {
            Self.resourceSessionKey($0) < Self.resourceSessionKey($1)
        }
        for key in keys {
            guard let runtime = active[key] else { continue }
            let observation = await runtime.existingProcessBindings()
            sourceAvailable = sourceAvailable && observation.sourceAvailable
            bindings += observation.bindings.map { Self.resourceBinding($0, key: key) }
        }
        let unchanged = !stopped && sessions.count == active.count
            && active.allSatisfy { sessions[$0.key] === $0.value }
        return .init(
            sourceAvailable: sourceAvailable && unchanged,
            bindings: unchanged ? bindings : bindings.map { Self.resourceBinding($0, key: nil) },
        )
    }
}

private extension IsolatedOrchestrationRuntime {
    static func resourceSessionKey(_ key: SessionKey) -> String {
        key.accountID.rawValue.uuidString + "/" + key.sessionID.rawValue.uuidString
    }

    static func resourceBinding(
        _ binding: OrchestrationProcessBinding, key: SessionKey?,
    ) -> OrchestrationProcessBinding {
        let valid = key.map { key in
            binding.accountID == key.accountID && binding.contexts.allSatisfy {
                $0.accountID == key.accountID && $0.sessionID == key.sessionID
            }
        } ?? false
        return .init(
            accountID: binding.accountID, sessionID: key?.sessionID, contexts: binding.contexts,
            runtimeIdentifier: binding.runtimeIdentifier, revision: binding.revision,
            identity: valid ? binding.identity : nil,
            state: valid ? binding.state : .bindingChanged,
        )
    }
}
