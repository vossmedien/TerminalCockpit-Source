import CompanionAPI
import CompanionFeature
import Foundation

/// Only live, already authenticated operations bind a queue ID. Missing after restart fails closed.
/// NativeInstructionJournal remains the sole durable execution/acceptance journal.
@MainActor
enum CockpitCompanionExecutionRegistry {
    private static var operations: [String: CockpitCompanionExecution] = [:]
    static func release(_ intentID: String) {
        operations.removeValue(forKey: intentID)?.permit.invalidate()
    }

    static func bind(_ operation: CockpitCompanionExecution, to intentID: String) throws {
        try operation.require()
        let terminal = operations.filter { key, _ in
            guard let receipt = NativeInstructionJournal.shared.records[key]?.receipt else { return false }
            return [.accepted, .resultSubmitted, .verified, .rejected, .failed].contains(receipt.phase)
        }
        for operation in terminal.values {
            operation.permit.invalidate()
        }
        operations = operations.filter { key, _ in
            guard let receipt = NativeInstructionJournal.shared.records[key]?.receipt else { return true }
            return ![.accepted, .resultSubmitted, .verified, .rejected, .failed].contains(receipt.phase)
        }
        if let existing = operations[intentID] {
            guard existing.permit.authentication == operation.permit.authentication else {
                throw CompanionEnvelopeFailure.invalidIdentity
            }
            try existing.require()
        } else {
            guard operations.count < 256 else { throw CompanionEnvelopeFailure.invalidIdentity }
            operations[intentID] = try operation.retainedForNativeInstruction()
        }
    }

    static func operation(for intentID: String) -> CockpitCompanionExecution? {
        operations[intentID]
    }
}
