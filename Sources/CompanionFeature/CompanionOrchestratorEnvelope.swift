import CompanionAPI
import Foundation

/// Keep current project routes publishable when retained coordination history fills one cloud record.
/// This trims what the iPhone presents only; native journals, Goals and effect-time binding checks stay intact.
enum CompanionOrchestratorEnvelope {
    /// The secure packet adds at most 2,304 header bytes plus 40 framing/nonce/tag bytes.
    /// Reserve 4 KiB rather than half the record; reevaluate this reserve if that wire format changes.
    static let budget = CompanionEnvelope.maximumPayloadBytes - 4096

    static func encode(_ original: CompanionOrchestratorSnapshot, updatedAt: Date) throws -> CompanionEnvelope {
        if let full = try envelope(original, updatedAt: updatedAt), full.payload.count <= budget {
            return full
        }
        CompanionOrchestratorSections.note(original)
        var snapshot = historyBounded(original)
        while true {
            if let fitted = try envelope(snapshot, updatedAt: updatedAt), fitted.payload.count <= budget {
                return fitted
            }
            guard shrink(&snapshot) else {
                // Only the routes are left: nothing may be discarded to make a status look fresh.
                throw CompanionPublicationFailure.oversized(kind: .orchestrator)
            }
        }
    }

    private static func historyBounded(_ original: CompanionOrchestratorSnapshot) -> CompanionOrchestratorSnapshot {
        var snapshot = original
        snapshot.observation = .init(
            state: original.observation?.state == .unavailable ? .unavailable : .partial,
            detail: [
                original.observation?.detail,
                "Aufgaben-/Kontakthistorie für die iPhone-Übertragung begrenzt; vollständiger Verlauf am Mac. "
                    + "Aktuelle Projektbindungen bleiben erhalten.",
            ].compactMap(\.self).joined(separator: " "),
        )
        snapshot.workflowTasks = original.workflowTasks?.sorted {
            if ($0.archivedAt == nil) != ($1.archivedAt == nil) {
                return $0.archivedAt == nil
            }
            return $0.observedAt > $1.observedAt
        }
        snapshot.projects = original.projects?.map { project in
            var bounded = project
            bounded.contacts = project.contacts.map { Array($0.sorted { $0.createdAt > $1.createdAt }.prefix(8)) }
            return bounded
        }
        return snapshot
    }

    /// One step smaller, history first; false when only the routes are left.
    private static func shrink(_ snapshot: inout CompanionOrchestratorSnapshot) -> Bool {
        if let tasks = snapshot.workflowTasks, !tasks.isEmpty {
            snapshot.workflowTasks = Array(tasks.prefix(tasks.count / 2))
            return true
        }
        if let completions = snapshot.completions, !completions.entries.isEmpty {
            // The completion archive is bounded but can still be the last straw. Halve it, then
            // drop it: the Mac keeps every record and the next tick republishes a fresh digest.
            snapshot.completions = completions.entries.count > 1
                ? completions.limited(to: completions.entries.count / 2) : nil
            return true
        }
        if snapshot.projects?.contains(where: { $0.contacts != nil }) == true {
            snapshot.projects = snapshot.projects?.map { project in
                var bounded = project; bounded.contacts = nil; return bounded
            }
            return true
        }
        return snapshot.shedDetail()
    }

    private static func envelope(
        _ snapshot: CompanionOrchestratorSnapshot, updatedAt: Date,
    ) throws -> CompanionEnvelope? {
        do { return try CompanionEnvelope.encode(snapshot, updatedAt: updatedAt) }
        catch CompanionEnvelopeFailure.oversized { return nil }
    }
}

enum CompanionPublicationFailure: LocalizedError {
    case oversized(kind: CompanionItemKind)

    var errorDescription: String? {
        switch self {
        case let .oversized(kind):
            "iPhone-Abgleich: Datenpaket \(kind.rawValue) überschreitet das Übertragungslimit; "
                + "dieser Status bleibt beim letzten Stand. Andere Nachrichten werden weiter übertragen."
        }
    }
}
