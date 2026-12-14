import CompanionAPI
import Foundation

/// The slow half of the orphan sweep: reading the alerts and state zones whole. It took about four
/// minutes on 13.10.2026, every ten minutes, and inside the sync tick it held up every iPhone
/// command meanwhile ("wartet auf den Mac", answers to questions that had moved on). It runs on its
/// own; the next tick removes what it found.
@MainActor
final class CompanionOrphanSweep {
    var job: Task<Void, Never>?
    var stored: [(zone: CompanionZone, items: [CompanionEnvelope])]?
    var failure: Error?
    var startedAt: Date?

    func reset() {
        job?.cancel()
        job = nil
        stored = nil
        failure = nil
        startedAt = nil
    }
}

extension CompanionBridge {
    private static let reconciledKey = "companion.alerts.reconciled-at"
    private static let processStart = Date()
    /// Reads both zones whole, 1,400 records and minutes of requests: an hour, as 1768 was refused.
    static let reconcileInterval: TimeInterval = 60 * 60
    /// The first sweep waits until the start has brought back the questions that are still open:
    /// Claude's attention, the input grace and the coordinator come some ticks after launch.
    static let startSettling: TimeInterval = 150

    /// Fixes the start time when the bridge is made, not at the first sweep.
    static func markProcessStart() {
        _ = processStart
    }

    /// Question records left in iCloud by an earlier run of the Mac: removals follow what this run
    /// uploaded, so a question that was gone before a restart stayed on the iPhone for good (six
    /// restarts on 29.09.2026 left several). After a start, and every hour, the alerts zone
    /// is read whole and every question that is not open now is removed. Sessions, chat and the
    /// orchestrator in the state zone had the same gap: a tile closed before a restart stayed on
    /// the iPhone. The read runs beside the tick (`CompanionOrphanSweep`); a later tick removes.
    func removeOrphanedRecords(current: Set<String>, now: Date) async throws {
        if let failure = orphanSweep.failure {
            orphanSweep.failure = nil
            throw failure
        }
        if let stored = orphanSweep.stored, let startedAt = orphanSweep.startedAt {
            orphanSweep.stored = nil
            try await removeOrphans(stored, current: current, now: now, read: now.timeIntervalSince(startedAt))
            // The interval counts from here: from the read's start, an 18-minute read (1714) made the
            // next one begin at once, and the zones were read without pause.
            defaults.set(now, forKey: Self.reconciledKey)
            return
        }
        let last = defaults.object(forKey: Self.reconciledKey) as? Date ?? .distantPast
        guard orphanSweep.job == nil, now.timeIntervalSince(Self.processStart) >= Self.startSettling,
              last < Self.processStart || now.timeIntervalSince(last) >= Self.reconcileInterval
        else { return }
        startOrphanRead(now: now)
    }

    private func startOrphanRead(now: Date) {
        let generation = connectionGeneration, transport = transport, sweep = orphanSweep, defaults = defaults
        sweep.startedAt = now
        sweep.job = Task { [weak self] in
            var stored: [(zone: CompanionZone, items: [CompanionEnvelope])] = []
            var failure: Error?
            do {
                for zone in [CompanionZone.alerts, .state] {
                    // Only the changes since the last sweep: the zone's whole history was 1,300 requests.
                    var cache = CompanionInventoryCache.load(zone, from: defaults)
                    try await cache.apply(transport.inventory(in: zone, since: cache.token))
                    cache.save(zone, to: defaults)
                    stored.append((zone, cache.items))
                }
            } catch { failure = error }
            // A disconnect started another generation and reset the sweep; its result is void.
            guard let self, generation == connectionGeneration, !isDisconnecting else { return }
            sweep.job = nil
            sweep.stored = failure == nil ? stored : nil
            sweep.failure = failure
        }
    }

    private func removeOrphans(
        _ stored: [(zone: CompanionZone, items: [CompanionEnvelope])], current: Set<String>, now: Date,
        read: TimeInterval,
    ) async throws {
        logInventory(stored.flatMap(\.items), current: current, read: read)
        forgetMissingRecords(stored.flatMap(\.items), current: current, readStarted: now.addingTimeInterval(-read))
        for (zone, items) in stored {
            // Saved by this run meanwhile (fast path) or on its way: not an orphan, whatever the read said.
            let orphans = Self.orphans(stored: items, current: current, now: now)
                .filter { uploading[$0.recordName] == nil && uploaded[$0.recordName] == nil }
            try await transport.delete(recordNames: orphans.map(\.recordName), in: zone)
            mirrorLedger.forget(orphans.map(\.recordName))
            for kind in Set(orphans.map(\.kind)) {
                logRemoval(orphans.filter { $0.kind == kind }.map(\.recordName), kind: kind)
            }
        }
    }

    /// A record iCloud no longer holds is uploaded again, even when the ledger says it went up
    /// (a zone recreated, a restart that adopted it). Saved after the read began: it just did not see it.
    private func forgetMissingRecords(_ stored: [CompanionEnvelope], current: Set<String>, readStarted: Date) {
        let held = Set(stored.map(\.recordName))
        let missing = current.filter { name in
            !held.contains(name) && !name.hasPrefix("heartbeat.")
                && mirrorLedger.savedAt[name].map { $0 < readStarted } != false
        }
        guard !missing.isEmpty else { return }
        missing.forEach { uploaded[$0] = nil }
        mirrorLedger.forget(missing)
    }

    /// Not open now, and not just written: the fast path may have saved a question after this
    /// sync's snapshot was taken. Milestones go once their push is long delivered.
    nonisolated static func orphans(
        stored: [CompanionEnvelope], current: Set<String>, now: Date,
    ) -> [CompanionEnvelope] {
        stored.filter { item in
            let age = now.timeIntervalSince(item.updatedAt)
            return switch item.kind {
            case .question, .session, .chat, .orchestrator, .inbox: !current.contains(item.recordName) && age > 60
            case .milestone: age > CompanionMilestone.lifetime
            default: false
            }
        }
    }
}
