import Foundation
import OrchestrationFeature
import PerformanceSupport

extension CockpitResourceObservation {
    mutating func addRuntimes(
        _ observation: OrchestrationProcessBindings, sessions: [CockpitResourceSessionBinding],
    ) {
        sources.append(.init(
            id: "orchestration-runtime", state: observation.sourceAvailable ? .available : .unavailable,
            observedAt: observation.sourceAvailable ? Date() : nil,
        ))
        for binding in observation.bindings {
            let identifier = "runtime:" + binding.accountID.rawValue.uuidString + "/"
                + (binding.sessionID?.rawValue.uuidString ?? "coordinator")
            let owned = runtimeOwners(binding, sessions: sessions)
            let valid = observation.sourceAvailable && binding.state == .observed && owned != nil
            sources.append(.init(
                id: identifier, state: valid ? .available : .transitioning,
                observedAt: valid ? Date() : nil,
            ))
            guard let identity = binding.identity else { continue }
            bindings.append(.init(
                id: identifier,
                revision: Self.runtimeRevision(binding),
                processIdentifier: identity.processIdentifier,
                expectedStart: valid ? .init(seconds: identity.seconds, microseconds: identity.microseconds) : nil,
                ownerIDs: owned ?? [],
            ))
        }
    }

    private static func runtimeRevision(_ binding: OrchestrationProcessBinding) -> String {
        let contexts = binding.contexts.map {
            [
                $0.accountID.rawValue.uuidString,
                $0.sessionID.rawValue.uuidString,
                $0.projectID.rawValue.uuidString,
                $0.threadID ?? "",
                $0.runtimeIdentifier,
            ].joined(separator: "/")
        }.sorted().joined(separator: "|")
        return [binding.runtimeIdentifier, String(binding.revision), contexts].joined(separator: "/")
    }

    private mutating func runtimeOwners(
        _ binding: OrchestrationProcessBinding, sessions: [CockpitResourceSessionBinding],
    ) -> Set<String>? {
        if binding.contexts.isEmpty, binding.sessionID == nil {
            let id = "coordinator:" + binding.accountID.rawValue.uuidString
            owners[id] = .init(id: id, accountID: binding.accountID.rawValue.uuidString)
            return [id]
        }
        var result = Set<String>()
        for context in binding.contexts {
            guard context.runtimeIdentifier == binding.runtimeIdentifier,
                  let session = sessions.first(where: {
                      $0.sessionID == context.sessionID && $0.projectID == context.projectID
                          && $0.accountID == binding.accountID && $0.accountID == context.accountID
                          && $0.threadID == context.threadID
                          && (binding.sessionID == nil || binding.sessionID == $0.sessionID)
                  }) else { return nil }
            owners[session.owner.id] = session.owner
            result.insert(session.owner.id)
        }
        if result.isEmpty, let id = binding.sessionID,
           let session = sessions.first(where: { $0.sessionID == id && $0.accountID == binding.accountID }) {
            owners[session.owner.id] = session.owner
            result.insert(session.owner.id)
        }
        return result.isEmpty ? nil : result
    }
}
