import CoreDomain
import Foundation

public enum BoardJourneyPending {
    public static let value = "journey-ausstehend"
    public static let label = BoardLabel.blockReasonPrefix + value
    /// How the lead's wake names the reason (`BoardPulse.wakeLines`).
    public static let reasonText = "Journey ausstehend (E2E-Zeile fehlt)"

    public enum Change: Equatable, Sendable {
        case add, remove
    }

    public static let comment = "Abnahme ohne E2E-Zeile: Label `\(label)` gesetzt. Keine Evidenzzeile der "
        + "Lead-Entscheidung beginnt mit „E2E:“, „Sichtbeleg:“ oder „Sichtprüfung:“. Mit der nachgereichten Zeile "
        + "(cockpit_lead_decision accepted auf denselben Commit) fällt das Label weg."

    /// The ticket's only block reason is the pending journey: it still waits for the lead (the E2E line), so
    /// pulse and wake keep it, unlike a ticket parked for another `grund:*`.
    public static func isOnlyReason(_ item: BoardItem) -> Bool {
        let reasons = item.labels.compactMap(BoardItem.blockReasonLabel)
        return reasons.contains(value) && reasons.allSatisfy { $0 == value }
    }

    public static func change(for item: BoardItem, evidence: BoardEvidence) -> Change? {
        guard !item.isClosed, item.binding != nil, [.inArbeit, .abnahme].contains(item.column) else { return nil }
        let marked = item.labels.contains { BoardItem.blockReasonLabel($0) == value }
        if evidence.hasE2EForCurrentCandidate {
            return marked ? .remove : nil
        }
        return evidence.acceptedWithoutVisibleCheck && !marked ? .add : nil
    }
}

public extension BoardWorkflow {
    /// Writes `change` against the listed revision (a stale one throws; the next pass judges again); the label's
    /// first setting comments once per write.
    @discardableResult
    func markJourneyPending(_ item: BoardItem, _ change: BoardJourneyPending.Change) async throws -> BoardItem {
        var next = item
        switch change {
        case .add: next.labels.insert(BoardJourneyPending.label)
        case .remove: next.labels = next.labels.filter { BoardItem.blockReasonLabel($0) != BoardJourneyPending.value }
        }
        let written = try await board.write(next, expectedRevision: item.revision)
        if change == .add {
            try? await board.comment(on: item.reference, text: BoardJourneyPending.comment)
        }
        return written
    }
}
