import Foundation

extension VoiceConversationController {
    static let historySaveDelay: Duration = .seconds(1)

    /// Transcript text arrives in many small pieces; encoding and writing the whole conversation
    /// for each piece cost a write per word. The pieces are saved together a second later.
    func scheduleHistorySave() {
        guard pendingHistorySave == nil else { return }
        pendingHistorySave = Task { [weak self] in
            try? await Task.sleep(for: Self.historySaveDelay)
            guard !Task.isCancelled else { return }
            self?.saveHistoryNow()
        }
    }

    func saveHistoryNow() {
        pendingHistorySave?.cancel()
        pendingHistorySave = nil
        history.save(record)
    }

    func startSynchronization() {
        guard let synchronization else { return }
        let epoch = generation
        syncTask = Task { [weak self] in
            // Abfrageschleife: Lease-Erneuerung alle 10 s, nur während eines Gesprächs (CloudKit-Lease ohne Push); endet mit dem Stopp.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, !Task.isCancelled, generation == epoch, isActive else { return }
                do {
                    try await synchronization.update(record)
                    guard generation == epoch else { return }
                    lastLeaseRefresh = Date()
                } catch {
                    await stop(
                        reason: "Die Verbindung zum gemeinsamen Gespräch ist unterbrochen. Bitte erneut fortsetzen.",
                    )
                    return
                }
            }
        }
        // Stop locally before the cloud lease's 35-second expiry, even if a CloudKit operation
        // is still waiting for a network response. Another device may take over after expiry.
        leaseWatchTask = Task { [weak self] in
            // Abfrageschleife: 5-s-Prüfung der 25-s-Lease-Frist (vor dem 35-s-Ablauf in der Cloud), nur während eines Gesprächs; endet mit dem Stopp.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled, generation == epoch, isActive else { return }
                await enforceLeaseDeadline(now: Date())
            }
        }
    }

    func enforceLeaseDeadline(now: Date) async {
        guard synchronization != nil, isActive, now.timeIntervalSince(lastLeaseRefresh) > 25 else { return }
        await stop(reason: "Die Geräteverbindung wurde unterbrochen. Bitte das Gespräch erneut fortsetzen.")
    }
}
