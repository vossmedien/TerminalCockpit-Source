import CoreDomain
import Foundation

/// TC#388: a lead accepted board-bound work without an E2E line. TC#185 left it at a warning on the receipt, so on
/// 11.12.2026 #347, #348 and #350 showed as „Abnahme ohne Grund“ although 27d8858d was accepted. The ticket now
/// carries the state: label `grund:journey-ausstehend` with one comment while the acceptance names no visible check,
/// and the label goes once the E2E proof for the current candidate is in, so the forward step moves it on. Only
/// bound tickets in „In Arbeit“ or „Abnahme“; `accepted` without the line is still not refused (TC#185).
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
