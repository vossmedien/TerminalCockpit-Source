import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// Bounded retries for a worker report whose lead acceptance keeps failing. The worker-report cycle
/// also runs on every inbox file event, and a failed attempt writes there again, so without a pause
/// one unresolved binding re-ran Git and goal reads several times per second (build 1604).
/// A changed fingerprint (report, lead binding, lead/worker tile, launch receipt) retries at once;
/// otherwise the wait doubles from the report tick up to five minutes. State is in memory only, so
/// a restart retries immediately. The report file stays until a later attempt succeeds.
struct LeadHandbackRetryBackoff {
    struct Key: Hashable {
        let session: SessionID
        let record: String
    }

    struct Entry: Equatable {
        var reason: String
        var fingerprint: String
        var failures: Int
        var due: Date
    }

    static let base: TimeInterval = 10 // runWorkerReportCycle runs every second 5 s tick.
    static let cap: TimeInterval = 5 * 60

    private(set) var entries: [Key: Entry] = [:]

    static func delay(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(cap, base * pow(2, Double(min(failures, 16) - 1)))
    }

    /// True when no failure is recorded, the observed state changed, or the wait has elapsed.
    func isDue(_ key: Key, fingerprint: String, now: Date) -> Bool {
        guard let entry = entries[key] else { return true }
        return entry.fingerprint != fingerprint || now >= entry.due
    }

    /// Records a failed attempt; returns true when this reason or state is new and worth one log line.
    @discardableResult
    mutating func recordFailure(_ key: Key, reason: String, fingerprint: String, now: Date) -> Bool {
        let previous = entries[key]
        let changed = previous?.reason != reason || previous?.fingerprint != fingerprint
        let failures = changed ? 1 : (previous?.failures ?? 0) + 1
        entries[key] = Entry(
            reason: reason, fingerprint: fingerprint, failures: failures,
            due: now.addingTimeInterval(Self.delay(afterFailures: failures)),
        )
        return changed
    }

    mutating func recordSuccess(_ key: Key) {
        entries[key] = nil
    }
}

@MainActor
enum LeadHandbackRetries {
    static var state = LeadHandbackRetryBackoff()
}

extension CockpitRootView {
    /// Cheap synchronous facts captureLeadHandback depends on; nil outside a managed worker report.
    /// Tile activity is left out on purpose: a busy lead toggles it every few seconds.
    func leadHandbackRetryGate(
        _ pending: PendingDelegationReport,
    ) -> (key: LeadHandbackRetryBackoff.Key, fingerprint: String)? {
        let id = pending.report.delegationID
        guard let worker = CockpitWorkerLinks.shared.worker(for: id),
              let link = CockpitWorkerLinks.shared.links[worker] else { return nil }
        let sessions = workspaceSessions
        let tiles = [link.parent, worker].map { session in
            sessions.session(session).map {
                String(describing: (
                    $0.projectID, $0.accountID, $0.effectiveHistoryAccountID, $0.threadID, $0.path, $0.permissions,
                ))
            } ?? "absent"
        }
        let binding = sessions.session(worker)
            .flatMap { orchestration?.projectLead(for: $0.projectID) }
        let records = NativeInstructionJournal.shared.records
        let journal = ["worker-handoff:" + id, "worker-report:" + pending.id].map { intent in
            records[intent].map {
                String(describing: ($0.receipt.phase, $0.receipt.launchState, $0.receipt.observedThreadID))
            } ?? "absent"
        }
        let fingerprint = ([pending.id, String(pending.data.hashValue), String(link.reported)]
            + tiles + [binding.map { String(describing: $0) } ?? "unbound"] + journal).joined(separator: "#")
        return (.init(session: link.parent, record: "worker-report:" + pending.id), fingerprint)
    }

    /// The same bounded retry for an external delegation's report, keyed by its launched worker.
    func externalHandbackRetryGate(
        _ pending: PendingDelegationReport,
    ) -> (key: LeadHandbackRetryBackoff.Key, fingerprint: String)? {
        let handoff = "worker-handoff:" + pending.report.delegationID
        guard let launch = NativeInstructionJournal.shared.records[handoff]?.receipt else { return nil }
        let worker = workspaceSessions.session(launch.target.sessionID)
        let binding = worker.flatMap { orchestration?.projectLead(for: $0.projectID) }
        let fingerprint = [
            pending.id, String(pending.data.hashValue),
            worker.map { String(describing: ($0.projectID, $0.accountID, $0.threadID, $0.path)) } ?? "absent",
            binding.map { String(describing: $0) } ?? "unbound",
            String(describing: (launch.phase, launch.launchState, launch.observedThreadID)),
        ].joined(separator: "#")
        return (.init(session: launch.target.sessionID, record: "external-report:" + pending.id), fingerprint)
    }
}
