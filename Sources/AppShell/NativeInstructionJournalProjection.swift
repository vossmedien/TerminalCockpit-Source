import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI

extension NativeInstructionJournal {
    /// Page through the existing journal before publishing readiness. History has a display
    /// limit; unresolved instructions leave safety fences only through `retireStale`, never here.
    static func recoverPendingRecords(
        _ store: any NativeInstructionPersistence,
    ) async throws -> [String: NativeInstructionRecord] {
        var recovered: [String: NativeInstructionRecord] = [:]
        var cursor: NativeInstructionReceipt?
        let pageSize = NativeInstructionRecord.maximumPending
        while true {
            let page = try await store.pendingNativeInstructions(limit: pageSize, after: cursor)
            for var record in page {
                if record.receipt.phase == .sending || record.receipt.launchState == .launching {
                    let revision = record.receipt.revision
                    guard revision < Int.max else { throw Failure.invalidTransition }
                    record.receipt.revision += 1
                    record.receipt.updatedAt = Date()
                    if record.receipt.phase == .sending {
                        record.receipt.phase = .unknown
                    }
                    if record.receipt.launchState == .launching {
                        record.receipt.launchState = .unknown
                    }
                    record.receipt.detail = "Start oder Versand beim Neustart ungeklärt; kein blinder Neuversand."
                    guard try await store.transitionNativeInstruction(record.receipt, expectedRevision: revision) else {
                        throw Failure.concurrentTransition
                    }
                }
                recovered[record.receipt.intentID] = record
            }
            guard page.count == pageSize else { return recovered }
            cursor = page.last?.receipt
        }
    }

    /// The first planned claim allocates the reserved tile. An identical concurrent claim reuses
    /// that exact stored tile rather than substituting its unused candidate ID.
    static func sameClaimTarget(_ stored: NativeInstructionReceipt, _ proposed: NativeInstructionReceipt) -> Bool {
        guard stored.launchPlan != nil, proposed.launchPlan != nil else { return stored.target == proposed.target }
        let old = stored.target, new = proposed.target
        return old.projectID == new.projectID && old.accountID == new.accountID
            && old.engineIdentifier == new.engineIdentifier && old.threadID == new.threadID
            && old.runtimeRevision == new.runtimeRevision
    }

    /// An open worker report's synchronous fences read its worker's launch receipt from the projection,
    /// however many newer receipts exist. Bounded by the open reports.
    static func keyed(
        _ kept: [NativeInstructionRecord], keepingReportLaunchesFrom projection: [String: NativeInstructionRecord],
    ) -> [String: NativeInstructionRecord] {
        let launches = Set(projection.values.compactMap { pinnedLaunch(of: $0.receipt) })
        let all = kept + projection.values.filter { launches.contains($0.receipt.intentID) }
        return Dictionary(all.map { ($0.receipt.intentID, $0) }, uniquingKeysWith: { $1 })
    }

    /// The one retention rule for worker reports: only an open report pins its launch, and the report
    /// itself ranks like any other receipt. `keyed` applies it and `wouldPrune` predicts it (TC#173).
    static func pinnedLaunch(of receipt: NativeInstructionReceipt) -> String? {
        guard receipt.authorizationScope == "worker-report",
              [.waiting, .sending, .submitted, .unknown].contains(receipt.phase) else { return nil }
        return try? CockpitRootView.workerReportHandoff(receipt.authorizationID)
    }

    /// Skip a rebuild only for settled receipts strictly older than the retained history, i.e. exactly
    /// the receipts the rebuild would drop again. Unresolved inputs, including every open worker report,
    /// and launches pinned by an open report never take this shortcut.
    func wouldPrune(_ record: NativeInstructionRecord) -> Bool {
        Self.wouldPrune(record, kept: records[record.receipt.intentID] != nil, index: pruneIndex())
    }

    /// The same decision for any projection, with its index built for this one call.
    static func wouldPrune(
        _ record: NativeInstructionRecord, from projection: [String: NativeInstructionRecord],
    ) -> Bool {
        wouldPrune(record, kept: projection[record.receipt.intentID] != nil, index: pruneIndex(of: projection))
    }

    private static func wouldPrune(_ record: NativeInstructionRecord, kept: Bool, index: PruneIndex) -> Bool {
        let receipt = record.receipt
        // A settled worker report is not exempt: `keyed` neither keeps it nor pins its launch, so the
        // exemption rebuilt the projection on every lookup only to drop the report again (TC#173).
        guard !kept, !receipt.isUnresolved else { return false }
        // workerReportHandoff only accepts this namespace; other receipts cannot be pinned launches.
        if receipt.intentID.hasPrefix("worker-handoff:"), index.reportLaunches.contains(receipt.intentID) {
            return false
        }
        return index.settled(aheadOf: receipt) >= Self.projectionLimit
    }

    /// What `wouldPrune` reads from the projection, built once per change of `records`: every
    /// lookup of an older receipt walked all records and decoded each report's authorization
    /// (1711 Time Profiler: ~900 samples, lookups by lead handbacks and ended workers).
    struct PruneIndex {
        /// One kept settled receipt in `pruneProjection`'s retention order: newest `queuedAt` first,
        /// ties by the larger receiptID (TC#178).
        struct SettledKey: Comparable {
            let queuedAt: Date
            let receiptID: String

            static func < (lhs: SettledKey, rhs: SettledKey) -> Bool {
                lhs.queuedAt != rhs.queuedAt ? lhs.queuedAt < rhs.queuedAt : lhs.receiptID < rhs.receiptID
            }
        }

        /// The launch intent of every kept open worker report (`pinnedLaunch`), as `keyed` pins them.
        let reportLaunches: Set<String>
        /// The kept settled receipts, ascending in the retention order.
        let settledKeys: [SettledKey]

        /// Receipts without their ID keep the historical `queuedAt`-only order.
        init(reportLaunches: Set<String>, settledQueuedAt: [Date]) {
            self.reportLaunches = reportLaunches
            settledKeys = settledQueuedAt.sorted().map { SettledKey(queuedAt: $0, receiptID: "") }
        }

        init(reportLaunches: Set<String>, settledKeys: [SettledKey]) {
            self.reportLaunches = reportLaunches
            self.settledKeys = settledKeys.sorted()
        }

        /// How many kept settled receipts were queued strictly after `date`.
        func settled(after date: Date) -> Int {
            var low = 0, high = settledKeys.count
            while low < high {
                let middle = (low + high) / 2
                if settledKeys[middle].queuedAt > date {
                    high = middle
                } else {
                    low = middle + 1
                }
            }
            return settledKeys.count - low
        }

        /// How many kept settled receipts `pruneProjection` retains ahead of `receipt`: a later
        /// `queuedAt`, or the same `queuedAt` with a larger receiptID.
        func settled(aheadOf receipt: NativeInstructionReceipt) -> Int {
            let candidate = SettledKey(queuedAt: receipt.queuedAt, receiptID: receipt.receiptID.uuidString)
            var low = 0, high = settledKeys.count
            while low < high {
                let middle = (low + high) / 2
                if settledKeys[middle] > candidate {
                    high = middle
                } else {
                    low = middle + 1
                }
            }
            return settledKeys.count - low
        }
    }

    func pruneIndex() -> PruneIndex {
        if let pruneMemo {
            return pruneMemo
        }
        let index = Self.pruneIndex(of: records)
        pruneMemo = index
        return index
    }

    static func pruneIndex(of projection: [String: NativeInstructionRecord]) -> PruneIndex {
        var launches = Set<String>(), settled: [PruneIndex.SettledKey] = []
        for kept in projection.values {
            if let launch = pinnedLaunch(of: kept.receipt) {
                launches.insert(launch)
            }
            if !kept.receipt.isUnresolved {
                settled.append(.init(
                    queuedAt: kept.receipt.queuedAt, receiptID: kept.receipt.receiptID.uuidString,
                ))
            }
        }
        return PruneIndex(reportLaunches: launches, settledKeys: settled)
    }

    func waitingRecords() -> [NativeInstructionRecord] {
        let all = records // also registers the observation the filter made
        if let waitingMemo {
            return waitingMemo
        }
        let waiting = all.values.filter {
            $0.receipt.phase == .waiting && ($0.receipt.launchPlan == nil || $0.receipt.launchState == .bound)
        }.sorted {
            if $0.receipt.queuedAt != $1.receipt.queuedAt {
                return $0.receipt.queuedAt < $1.receipt.queuedAt
            }
            return $0.receipt.receiptID.uuidString < $1.receipt.receiptID.uuidString
        }
        waitingMemo = waiting
        return waiting
    }

    func receipts(limit: Int) -> [NativeInstructionReceipt] {
        let count = max(0, min(limit, Self.projectionLimit))
        let all = records // also registers the observation the sort made
        if let newestMemo {
            return Array(newestMemo.prefix(count))
        }
        let newest = all.values.map { ($0.receipt, $0.receipt.receiptID.uuidString) }.sorted {
            $0.0.queuedAt != $1.0.queuedAt ? $0.0.queuedAt > $1.0.queuedAt : $0.1 < $1.1
        }.map(\.0)
        newestMemo = newest
        return Array(newest.prefix(count))
    }
}
