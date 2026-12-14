import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// The final result for an instruction that waited, or nil while it still waits in time;
    /// `reason` nil means it was typed.
    static func queuedInstructionReport(
        _ state: UserInstructionState?, since: Date, now: Date,
    ) -> (reason: CompanionCommandResult.Reason?, detail: String?)? {
        switch state {
        case .waiting where now.timeIntervalSince(since) >= CockpitCompanionQueuedInstructions.reportedUntil:
            (.alreadyProcessed, instructionStillWaiting)
        case .waiting:
            nil
        case .delivered:
            (nil, nil)
        case .submitted where now.timeIntervalSince(since) < CockpitCompanionQueuedInstructions.reportedUntil:
            nil
        case .submitted, .unknown:
            (.alreadyProcessed, deliveryUnclear)
        case .dropped:
            (.targetGone, instructionDropped)
        case .expired:
            (.targetGone, instructionExpired)
        case nil:
            (.alreadyProcessed, instructionUnknown)
        }
    }
}
