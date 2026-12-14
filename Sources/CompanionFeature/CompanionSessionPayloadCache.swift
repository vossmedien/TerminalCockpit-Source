import CompanionAPI
import Foundation

struct CompanionSessionPayloadCache: Sendable {
    private struct Entry: Sendable {
        let snapshot: CompanionSessionSnapshot
        let payload: Data
        /// Computed on first use, on the encoder's task: a session's JSON is parsed once per change.
        var material: CompanionMirrorMaterial?
    }

    private var entries: [UUID: Entry] = [:]
    /// The coordinator status as last encoded: it is one large record, rebuilt every tick mostly equal.
    private var orchestrator: (
        snapshot: CompanionOrchestratorSnapshot, envelope: CompanionEnvelope, material: CompanionMirrorMaterial?,
    )?

    mutating func envelopes(
        for sessions: [CompanionSessionSnapshot], updatedAt: Date,
        encode: (CompanionSessionSnapshot) throws -> Data = {
            try CompanionEnvelope.encode($0, updatedAt: .distantPast).payload
        },
    ) throws -> [CompanionEnvelope] {
        // Only current sessions are kept; a failed encoding leaves the previous entries as they were.
        var current: [UUID: Entry] = [:]
        current.reserveCapacity(sessions.count)
        let items = try sessions.map { session in
            let known = (current[session.sessionID] ?? entries[session.sessionID]).flatMap {
                $0.snapshot == session ? $0 : nil
            }
            let payload = try known?.payload ?? encode(session)
            current[session.sessionID] = Entry(snapshot: session, payload: payload, material: known?.material)
            return CompanionEnvelope(
                kind: CompanionSessionSnapshot.kind, id: session.itemID, schemaVersion: CompanionSchema.version,
                updatedAt: updatedAt, payload: payload, origin: .locallyEncoded,
            )
        }
        entries = current
        return items
    }

    /// The coordinator status, encoded only when it differs from the last one (`encode` fits it to
    /// the record limit); an unchanged status gets the current tick's date.
    mutating func orchestratorEnvelope(
        for snapshot: CompanionOrchestratorSnapshot, updatedAt: Date,
        encode fit: (CompanionOrchestratorSnapshot, Date) throws -> CompanionEnvelope =
            CompanionOrchestratorEnvelope.encode,
    ) throws -> CompanionEnvelope {
        if let orchestrator, orchestrator.snapshot == snapshot {
            let known = orchestrator.envelope
            return CompanionEnvelope(
                kind: known.kind, id: known.id, schemaVersion: known.schemaVersion, updatedAt: updatedAt,
                payload: known.payload, origin: known.origin,
            )
        }
        orchestrator = nil
        let envelope = try fit(snapshot, updatedAt)
        orchestrator = (snapshot, envelope, nil)
        return envelope
    }

    /// Sessions and the orchestrator without what only ages; anything else counts exactly.
    mutating func material(of item: CompanionEnvelope) -> CompanionMirrorMaterial {
        switch item.kind {
        case .session:
            guard let id = UUID(uuidString: item.id), let entry = entries[id] else { return .init(aging: item.payload) }
            if let known = entry.material {
                return known
            }
            let material = CompanionMirrorMaterial(aging: item.payload)
            entries[id]?.material = material
            return material
        case .orchestrator:
            if let known = orchestrator?.material {
                return known
            }
            let material = CompanionMirrorMaterial(aging: item.payload)
            orchestrator?.material = material
            return material
        default:
            return .init(exact: item.payload)
        }
    }

    mutating func removeAll() {
        entries.removeAll()
        orchestrator = nil
    }
}
