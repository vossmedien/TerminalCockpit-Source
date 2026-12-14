import CoreDomain
import Foundation

extension CockpitWorkerLinks {
    /// Structured terminal queues still have no durable paste/Return boundary. Only the native
    /// journal can distinguish an unsent instruction from one already accepted across restart.
    static func recoveringPersistedInput(_ entry: CockpitQueuedInput) -> CockpitQueuedInput {
        guard entry.nativeIntentID == nil else { return entry }
        return .init(
            id: entry.id, text: entry.text, sender: entry.sender, legacyDeliveryUncertain: true,
            queuedAt: entry.queuedAt ?? Date(),
        )
    }

    func queueNativeInstruction(_ record: NativeInstructionRecord) {
        guard record.receipt.phase == .waiting,
              let sender = SessionInputSender(rawValue: record.senderIdentifier) else { return }
        let session = record.receipt.target.sessionID
        guard queuedInputs[session]?.contains(where: { $0.id == record.receipt.receiptID }) != true else { return }
        queuedInputs[session, default: []].append(.init(
            id: record.receipt.receiptID, text: record.text, sender: sender,
            nativeIntentID: record.receipt.intentID, queuedAt: record.receipt.queuedAt,
        ))
    }

    func firstInput(for session: SessionID) -> CockpitQueuedInput? {
        queuedInputs[session]?.first
    }

    /// Acknowledgement by identity removes exactly one action, even with identical text. A direct
    /// user message may be delivered ahead of the queue's head (`nextInput`).
    func acknowledgeInput(_ entry: CockpitQueuedInput, for session: SessionID) {
        guard let index = queuedInputs[session]?.firstIndex(where: { $0.id == entry.id }) else { return }
        if index == 0 {
            _ = popInput(for: session)
            return
        }
        queuedInputs[session]?.remove(at: index)
        if let intentID = entry.nativeIntentID {
            directInputInitialAttempts.remove(intentID)
        }
        lastInputAt[session] = Date()
        save()
    }

    func restoreNativeInputs() {
        for record in NativeInstructionJournal.shared.waitingRecords() {
            queueNativeInstruction(record)
        }
    }
}
