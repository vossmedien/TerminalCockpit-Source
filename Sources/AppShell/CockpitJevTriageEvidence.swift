import CoreDomain
import Foundation
import OrchestrationFeature

/// Correlates proposed skips with the controller's actual post-filter selection.
@MainActor
final class CockpitJevTriageEvidence {
    private struct Round {
        let id = UUID()
        let generation: UInt64
        let records: [OrchestrationTaskID: DecisionRecord]
        let verdicts: [OrchestrationTaskID: OrchestrationTriageVerdict]
    }

    private let ledger = CockpitJevEffectEvidence()
    private var pending: Round?

    func begin(
        _ verdicts: [OrchestrationTaskID: OrchestrationTriageVerdict],
        records: [OrchestrationTaskID: DecisionRecord], jev: CockpitJev, at: Date,
    ) {
        let selected = verdicts.filter { id, verdict in
            verdict.skips && verdict.operationID != nil && records[id]?.verdict == verdict.state
                && records[id]?.confidence == verdict.confidence
        }
        let round = Round(
            generation: jev.generation, records: records.filter { selected[$0.key] != nil }, verdicts: selected,
        )
        pending = round
        ledger.retain(keys: Set(selected.values.compactMap { $0.operationID?.uuidString } + [round.id.uuidString]))
        for (id, verdict) in selected {
            guard let record = round.records[id], let operation = verdict.operationID,
                  let effect = ledger.observe(
                      key: operation.uuidString, kind: .sessionAssessmentSkipped, status: .unknown,
                      reason: .missingEvidence, operationID: operation, at: at,
                  ) else { continue }
            jev.recordEffect(record, effect: effect)
        }
    }

    func matchesCompleteRound(_ verdicts: [OrchestrationTaskID: OrchestrationTriageVerdict]) -> Bool {
        guard let pending, !pending.records.isEmpty, Set(pending.records.keys) == Set(verdicts.keys)
        else { return false }
        return matches(verdicts, round: pending)
    }

    /// A mismatched operation cannot settle a newer round, even if it reused the same verdict.
    private func matches(_ verdicts: [OrchestrationTaskID: OrchestrationTriageVerdict], round: Round) -> Bool {
        verdicts.allSatisfy { id, verdict in
            verdict.skips && round.verdicts[id]?.operationID == verdict.operationID
                && round.verdicts[id]?.sourceRevision == verdict.sourceRevision
                && round.records[id]?.verdict == verdict.state && round.records[id]?.confidence == verdict.confidence
        }
    }

    func confirm(
        _ skipped: [OrchestrationTaskID: OrchestrationTriageVerdict], roundSkipped: Bool,
        jev: CockpitJev, at: Date,
    ) -> Set<OrchestrationTaskID> {
        guard let round = pending, matches(skipped, round: round) else { return [] }
        pending = nil
        var confirmed = Set<OrchestrationTaskID>()
        for (id, record) in round.records {
            guard let operation = round.verdicts[id]?.operationID else { continue }
            let live = round.generation == jev.generation && record.mode == .live
                && jev.mode(.sessionState, project: record.project) == .live
                && record.confidence >= jev.settings.threshold(for: .sessionState)
            let applied = skipped[id] != nil && live
            let reason: DecisionEffect.Reason = live ? .authorizationDenied : .staleSituation
            if let effect = ledger.observe(
                key: operation.uuidString, kind: .sessionAssessmentSkipped,
                status: applied ? .applied : .fallback, reason: applied ? .confidencePassed : reason,
                operationID: operation, at: at,
            ) {
                jev.recordEffect(record, effect: effect)
            }
            if applied {
                confirmed.insert(id)
            }
        }
        if roundSkipped, !confirmed.isEmpty, confirmed == Set(round.records.keys),
           let receipt = ledger.skippedRound(key: round.id, at: at) {
            for record in round.records.values {
                jev.recordEffect(record, effect: receipt)
            }
            jev.noteSkippedRound(Array(round.records.values))
        }
        return confirmed
    }
}
