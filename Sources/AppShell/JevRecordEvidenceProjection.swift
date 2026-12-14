import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature

/// Read-only presentation metadata. Mode, agreement and eligibility never establish execution.
struct JevRecordEvidenceProjection {
    struct Effect: Identifiable {
        let operationID: UUID
        let kind: DecisionEffect.Kind
        var status: DecisionEffect.Status
        var reason: DecisionEffect.Reason?
        let revision: UInt64
        let at: Date

        var id: String {
            "\(kind.rawValue):\(operationID.uuidString)"
        }
    }

    let outcomeSource: DecisionOutcomeSource?
    let hasOutcome: Bool
    let effects: [Effect]
    let delegation: DecisionDelegationRecommendation?

    init(_ record: DecisionRecord) {
        hasOutcome = record.outcome != nil
        outcomeSource = hasOutcome ? record.outcomeSource : nil
        effects = Self.latestEffects(record)
        // Historical hints are displayed without becoming a current routing recommendation.
        delegation = DecisionDelegationRecommendation(record: record, minimumConfidence: 0)
    }

    private static func latestEffects(_ record: DecisionRecord) -> [Effect] {
        var latest: [String: Effect] = [:]
        for observation in record.effects ?? [] {
            let invalidExecution = observation.status == .applied && record.mode != .live
            let effect = Effect(
                operationID: observation.operationID, kind: observation.kind,
                status: invalidExecution ? .unknown : observation.status,
                reason: invalidExecution ? .missingEvidence : observation.reason,
                revision: observation.revision, at: observation.at,
            )
            guard let prior = latest[effect.id] else { latest[effect.id] = effect; continue }
            if effect.revision > prior.revision || (effect.revision == prior.revision && effect.at > prior.at) {
                latest[effect.id] = effect
            } else if effect.revision == prior.revision, effect.at == prior.at,
                      effect.status != prior.status || effect.reason != prior.reason {
                var conflict = prior
                conflict.status = .unknown
                conflict.reason = nil
                latest[effect.id] = conflict
            }
        }
        return latest.values.sorted {
            if $0.at != $1.at {
                return $0.at > $1.at
            }
            return $0.id < $1.id
        }
    }
}
