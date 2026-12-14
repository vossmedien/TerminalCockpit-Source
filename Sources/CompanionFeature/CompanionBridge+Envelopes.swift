import CompanionAPI
import Foundation

extension CompanionBridge {
    struct Publication: Sendable {
        let items: [CompanionEnvelope]
        let cache: CompanionSessionPayloadCache
        let omittedOrchestrator: Bool
        /// Every record but the heartbeat; computed here, off the main actor.
        let materials: [String: CompanionMirrorMaterial]
    }

    nonisolated static func envelopes(
        _ snapshot: CompanionMacSnapshot, level: CompanionAccessLevel, now: Date, heartbeatDue: Bool,
        dashboardURL: String? = nil, cache: CompanionSessionPayloadCache,
    ) async throws -> Publication {
        try await Task.detached(priority: .utility) {
            var cache = cache
            var items: [CompanionEnvelope] = []
            var omittedOrchestrator = false
            if heartbeatDue {
                try items.append(CompanionEnvelope.encode(CompanionHeartbeat(
                    macName: snapshot.macName, appBuild: snapshot.appBuild, accessLevel: level, sentAt: now,
                    dashboardURL: dashboardURL,
                ), updatedAt: now))
            }
            if let orchestrator = snapshot.orchestrator {
                do {
                    try items.append(cache.orchestratorEnvelope(for: orchestrator, updatedAt: now))
                } catch let error as CompanionPublicationFailure {
                    guard case .oversized(kind: .orchestrator) = error else { throw error }
                    omittedOrchestrator = true
                }
            }
            // Initial inventories can contain hundreds of sessions. Current status and replies
            // must reach the phone before that backlog; each record keeps its own upload receipt.
            items += try snapshot.chat.map { try CompanionEnvelope.encode($0, updatedAt: $0.createdAt) }
            items += try snapshot.questions.map { try CompanionEnvelope.encode($0, updatedAt: now) }
            items += try cache.envelopes(for: snapshot.sessions, updatedAt: now)
            items += try snapshot.inbox.map { try CompanionEnvelope.encode($0, updatedAt: $0.updatedAt) }
            var materials: [String: CompanionMirrorMaterial] = [:]
            materials.reserveCapacity(items.count)
            for item in items where item.kind != .heartbeat {
                materials[item.recordName] = cache.material(of: item)
            }
            return Publication(
                items: items, cache: cache, omittedOrchestrator: omittedOrchestrator, materials: materials,
            )
        }.value
    }
}
