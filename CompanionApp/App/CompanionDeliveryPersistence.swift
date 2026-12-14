import CompanionAPI
import Foundation

@MainActor
extension CompanionCommands {
    /// Age/count limits apply only to final receipts. Neither timeout nor dismissal resolves an unknown outcome.
    func retainedDeliveries(_ entries: [TrackedDelivery], now: Date) -> [TrackedDelivery] {
        let cutoff = now.addingTimeInterval(-CompanionCommandResult.retention)
        let settled = entries.filter { delivery in
            guard isSettledDelivery(delivery, now: now) else { return false }
            return (delivery.settledAt ?? delivery.command.createdAt) > cutoff
        }.suffix(30)
        let retainedIDs = Set(settled.map(\.id))
        return entries.filter { !isSettledDelivery($0, now: now) || retainedIDs.contains($0.id) }
    }

    private func isSettledDelivery(_ delivery: TrackedDelivery, now: Date) -> Bool {
        guard delivery.uploadPending != true, !uploading.contains(delivery.id),
              let verdict = currentVerdict(of: delivery), verdict.receipt?.isUnresolved != true else { return false }
        switch state(of: delivery, now: now) {
        case .delivered, .alreadyHandled, .failed: return true
        case .sending, .sent, .waitingForInput, .unclear: return false
        }
    }

    @discardableResult
    func track(_ command: CompanionCommand, label: String, questionAskedAt: Date? = nil, now: Date = Date()) -> Bool {
        guard deliveryStoreAvailable else {
            recordStorageFailure(deliveryStorageError ?? CompanionDeliveryStore.Failure.unavailable
                .localizedDescription)
            recordDeliveryFailure(deliveryStorageError)
            return false
        }
        if let existing = deliveries.first(where: { $0.id == command.commandID }),
           !(existing.uploadFailed && existing.verdict == nil) {
            recordDeliveryFailure(CompanionDeliveryStore.Failure.existing.localizedDescription)
            return false
        }
        var delivery = TrackedDelivery(command: command.withoutImage(), label: label)
        delivery.uploadPending = true
        delivery.questionAskedAt = questionAskedAt ?? command.questionID.flatMap { sync.questions[$0]?.askedAt }
        let candidate = retainedDeliveries(deliveries.filter { $0.id != command.commandID } + [delivery], now: now)
        guard persistDeliveries(candidate) else {
            recordDeliveryFailure(deliveryStorageError)
            return false
        }
        deliveries = candidate
        retainedPictures.retain(command.imageData, for: command.commandID)
        return true
    }

    func markNeverStarted(_ id: UUID) {
        guard let index = deliveries.firstIndex(where: { $0.id == id }) else { return }
        deliveries[index].uploadFailed = true
        deliveries[index].uploadPending = false
        deliveries[index].uploadNeverStarted = true
        saveDeliveries()
    }

    @discardableResult
    func saveDeliveries() -> Bool {
        persistDeliveries(deliveries)
    }

    private func persistDeliveries(_ entries: [TrackedDelivery]) -> Bool {
        guard deliveryStoreAvailable else {
            recordStorageFailure(deliveryStorageError ?? CompanionDeliveryStore.Failure.unavailable
                .localizedDescription)
            return false
        }
        do {
            try deliveryStore.save(entries)
            return true
        } catch {
            recordStorageFailure(
                String(localized: "Zustellverlauf konnte lokal nicht gesichert werden: \(error.localizedDescription)"),
            )
            return false
        }
    }
}
