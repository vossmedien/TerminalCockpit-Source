import CoreDomain
import Foundation
import OrchestrationFeature
import PerformanceSupport
import TerminalAPI
import TerminalHostRuntimeAdapter

struct CockpitResourceSessionBinding: Equatable, Sendable {
    let sessionID: SessionID
    let projectID: ProjectID
    let accountID: AccountID
    let threadID: String?
    let hostKey: String
    let processIdentifier: Int32?
    let identity: TerminalProcessIdentity?

    var owner: ProcessResourceOwner {
        .init(
            id: sessionID.rawValue.uuidString, projectID: projectID.rawValue.uuidString,
            sessionID: sessionID.rawValue.uuidString, accountID: accountID.rawValue.uuidString,
        )
    }

    var revision: String {
        [accountID.rawValue.uuidString, projectID.rawValue.uuidString, threadID ?? "", hostKey]
            .joined(separator: "/")
    }
}

enum CockpitResourceHostObservation: Sendable {
    case available(HostResourceInventory)
    case absent
    case unavailable

    static func read() -> Self {
        do {
            guard let inventory = try HostSessionLookup.resourceInventory() else { return .absent }
            return .available(inventory)
        } catch { return .unavailable }
    }
}

struct CockpitResourceInfrastructureBinding: Equatable, Sendable {
    let id: String
    let revision: String
    let processIdentifier: Int32
    let identity: TerminalProcessIdentity?
}

/// Combines existing authorities. Unvalidated CLI PIDs remain unassigned, never recaptured as proof.
struct CockpitResourceObservation {
    var owners: [String: ProcessResourceOwner] = [:]
    var bindings: [ProcessResourceObservation.Binding] = []
    var sources: [ProcessResourceObservation.Source] = []
    var attachedOwnerIDs = Set<String>()

    static func project(
        app: TerminalProcessIdentity, sessions: [CockpitResourceSessionBinding],
        host: CockpitResourceHostObservation, runtimes: OrchestrationProcessBindings,
        coordinator: CockpitResourceInfrastructureBinding?,
    ) -> ProcessResourceObservation {
        var result = Self()
        result.addApp(app)
        result.addHost(host, sessions: sessions)
        result.addSessions(sessions)
        result.addRuntimes(runtimes, sessions: sessions)
        if let coordinator {
            result.addCoordinator(coordinator)
        }
        return .init(
            owners: Array(result.owners.values), bindings: result.bindings, sources: result.sources,
            attachedOwnerIDs: result.attachedOwnerIDs,
        )
    }

    private mutating func addApp(_ app: TerminalProcessIdentity) {
        owners["cockpit-app"] = .init(id: "cockpit-app")
        bindings.append(.init(
            id: "cockpit-app", revision: "app", processIdentifier: app.processIdentifier,
            expectedStart: .init(seconds: app.seconds, microseconds: app.microseconds), ownerIDs: ["cockpit-app"],
        ))
        sources.append(.init(id: "cockpit-app", state: .available, observedAt: Date()))
    }

    private mutating func addHost(
        _ observation: CockpitResourceHostObservation, sessions: [CockpitResourceSessionBinding],
    ) {
        switch observation {
        case .absent:
            sources.append(.init(id: "terminal-host", state: .absent, observedAt: Date()))
        case .unavailable:
            sources.append(.init(id: "terminal-host", state: .unavailable, observedAt: nil))
        case let .available(host):
            owners["terminal-host"] = .init(id: "terminal-host")
            let peer = host.peerIdentity
            bindings.append(.init(
                id: "terminal-host", revision: "host", processIdentifier: peer.processIdentifier,
                expectedStart: .init(seconds: peer.seconds, microseconds: peer.microseconds),
                ownerIDs: ["terminal-host"],
            ))
            sources.append(.init(id: "terminal-host", state: .available, observedAt: host.capturedAt))
            for entry in host.sessions {
                let session = sessions.first { $0.hostKey == entry.key }
                if let session {
                    owners[session.owner.id] = session.owner
                    if entry.attached {
                        attachedOwnerIDs.insert(session.owner.id)
                    }
                }
                let identity = session?.identity.flatMap {
                    $0.processIdentifier == entry.processIdentifier ? $0 : nil
                }
                bindings.append(.init(
                    id: "host-session:" + entry.key, revision: session?.revision ?? entry.key,
                    processIdentifier: entry.processIdentifier,
                    expectedStart: identity.map { .init(seconds: $0.seconds, microseconds: $0.microseconds) },
                    ownerIDs: session.map { [$0.owner.id] } ?? [],
                ))
            }
        }
    }

    private mutating func addSessions(_ sessions: [CockpitResourceSessionBinding]) {
        for session in sessions {
            guard let pid = session.processIdentifier else { continue }
            owners[session.owner.id] = session.owner
            let identity = session.identity.flatMap { $0.processIdentifier == pid ? $0 : nil }
            bindings.append(.init(
                id: "terminal:" + session.owner.id, revision: session.revision, processIdentifier: pid,
                expectedStart: identity.map { .init(seconds: $0.seconds, microseconds: $0.microseconds) },
                ownerIDs: [session.owner.id],
            ))
            sources.append(.init(
                id: "terminal:" + session.owner.id, state: identity == nil ? .unavailable : .available,
                observedAt: identity == nil ? nil : Date(),
            ))
        }
    }

    private mutating func addCoordinator(_ coordinator: CockpitResourceInfrastructureBinding) {
        let identity = coordinator.identity.flatMap {
            $0.processIdentifier == coordinator.processIdentifier ? $0 : nil
        }
        owners[coordinator.id] = .init(id: coordinator.id)
        bindings.append(.init(
            id: coordinator.id, revision: coordinator.revision, processIdentifier: coordinator.processIdentifier,
            expectedStart: identity.map { .init(seconds: $0.seconds, microseconds: $0.microseconds) },
            ownerIDs: [coordinator.id],
        ))
        sources.append(.init(
            id: coordinator.id, state: identity == nil ? .unavailable : .available,
            observedAt: identity == nil ? nil : Date(),
        ))
    }
}
