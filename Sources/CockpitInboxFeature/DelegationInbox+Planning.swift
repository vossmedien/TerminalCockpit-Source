import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// A taken request stays on disk while it is planned. Taking it used to delete the file, so an app
/// restart during the coordinator's plan left only a receipt on "received" and nothing that could
/// plan it again (303f29d8, AhoiBrowser lead, 13.10.: received 06:30:46, restart 06:31, never planned).
public extension DelegationInbox {
    static let planningPrefix = "planning-"
    static let replanningPrefix = "replanning-"

    /// Plannings an earlier run of the app began and did not finish.
    struct InterruptedPlannings: Equatable, Sendable {
        /// Interrupted once: planned again, exactly once, under the same delegation ID.
        public var replan: [DelegationRequest] = []
        /// Interrupted again while being planned anew: declined, so the requester can resubmit.
        public var abandoned: [DelegationRequest] = []

        public init(replan: [DelegationRequest] = [], abandoned: [DelegationRequest] = []) {
            self.replan = replan
            self.abandoned = abandoned
        }
    }

    /// Moves the waiting requests to planning files, oldest first; `finishPlanning` removes them.
    /// With `ids`, only those requests are claimed and every other file stays put.
    func claimRequests(ids: Set<String>? = nil) -> [DelegationRequest] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manager = FileManager.default
        let names = (try? InboxListingCache.shared.names(in: directory)) ?? []
        let wanted = ids.map { Set($0.map { "request-\($0).json" }) }
        let requests: [DelegationRequest] = names
            .filter { $0.hasPrefix("request-") && $0.hasSuffix(".json") && wanted?.contains($0) != false }
            .compactMap { name in
                let url = directory.appending(path: name)
                guard let request = (try? Data(contentsOf: url))
                    .flatMap({ try? decoder.decode(DelegationRequest.self, from: $0) }),
                    ExternalDelegationReceipt.isValidID(request.id)
                else {
                    try? manager.removeItem(at: url)
                    return nil
                }
                let planning = directory.appending(path: Self.planningPrefix + request.id + ".json")
                try? manager.removeItem(at: planning)
                // Without the planning file a restart would lose it again; the plan still runs.
                if (try? manager.moveItem(at: url, to: planning)) == nil {
                    try? manager.removeItem(at: url)
                }
                return request
            }
        return requests.sorted { $0.createdAt < $1.createdAt }
    }

    /// The plan reached its outcome (pending approval, start, forward or decline).
    func finishPlanning(_ id: String) {
        guard ExternalDelegationReceipt.isValidID(id) else { return }
        for prefix in [Self.planningPrefix, Self.replanningPrefix] {
            try? FileManager.default.removeItem(at: directory.appending(path: prefix + id + ".json"))
        }
    }

    /// Read once at launch, before this run takes any request; only files of already decided
    /// requests are removed here. A retry is spent by `beginReplanning` when its plan starts.
    func interruptedPlannings() -> InterruptedPlannings {
        let manager = FileManager.default
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let names = ((try? manager.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        var found = InterruptedPlannings()
        for name in names where name.hasSuffix(".json") {
            let again = name.hasPrefix(Self.replanningPrefix)
            guard again || name.hasPrefix(Self.planningPrefix) else { continue }
            let url = directory.appending(path: name)
            guard let request = (try? Data(contentsOf: url))
                .flatMap({ try? decoder.decode(DelegationRequest.self, from: $0) }),
                ExternalDelegationReceipt.isValidID(request.id), !isDecided(request.id)
            else {
                try? manager.removeItem(at: url)
                continue
            }
            if again {
                found.abandoned.append(request)
            } else {
                found.replan.append(request)
            }
        }
        let retried = Set(found.abandoned.map(\.id))
        found.replan = found.replan.filter { !retried.contains($0.id) }.sorted { $0.createdAt < $1.createdAt }
        return found
    }

    /// Spends the one retry right before the plan runs again: a further interruption then declines it.
    func beginReplanning(_ id: String) {
        guard ExternalDelegationReceipt.isValidID(id) else { return }
        let manager = FileManager.default
        let planning = directory.appending(path: Self.planningPrefix + id + ".json")
        let replanning = directory.appending(path: Self.replanningPrefix + id + ".json")
        guard manager.fileExists(atPath: planning.path) else { return }
        try? manager.removeItem(at: replanning)
        try? manager.moveItem(at: planning, to: replanning)
    }

    /// Declines an interrupted request's undecided receipt; its files go only once nothing is
    /// left undecided, so a restart before the decline is saved finds the request again.
    func declineInterrupted(id: String, reason: String, now: Date = Date()) -> (declined: Bool, settled: Bool) {
        let declined = declineUndecided(id: id, reason: reason, now: now)
        let settled = declined || externalReceipt(id: id)?.state != .received
        if settled {
            finishPlanning(id)
        }
        return (declined, settled)
    }

    /// Receipts still on "received" whose request no file holds any more, last written before
    /// `cutoff`: requests taken by an app version that deleted them before planning. Forwarded
    /// requests carry a reason and stay untouched.
    func orphanedReceipts(before cutoff: Date) -> [ExternalDelegationReceipt] {
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        return recentReceipts(limit: .max).filter { receipt in
            receipt.state == .received && receipt.reason == nil && receipt.updatedAt < cutoff
                && !["request-", Self.planningPrefix, Self.replanningPrefix]
                .contains { names.contains($0 + receipt.id + ".json") }
        }
    }

    /// Forwards written before `forwarded` existed stayed on "received" with the forward as reason,
    /// so the coordinator's inventory kept showing them as open (21 on 13.10., some since 03:05).
    /// Each such receipt whose request no file holds any more gets its final state; returns the count.
    @discardableResult
    func settleLegacyForwards() -> Int {
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        var settled = 0
        for var receipt in recentReceipts(limit: .max) where receipt.state == .received && receipt.reason != nil
            && receipt.externalAgentID.isEmpty
            && !["request-", Self.planningPrefix, Self.replanningPrefix].contains(where: {
                names.contains($0 + receipt.id + ".json")
            }) && names.contains("forwarded-\(receipt.id).md") {
            receipt.state = .forwarded
            if (try? save(receipt)) != nil {
                settled += 1
            }
        }
        return settled
    }

    /// Declines a receipt that is still undecided, session or external; a decided one stays.
    @discardableResult
    func declineUndecided(id: String, reason: String, now: Date = Date()) -> Bool {
        guard var receipt = externalReceipt(id: id), receipt.state == .received else { return false }
        receipt.state = .declined
        receipt.reason = ExternalDelegationReceipt.redactedSummary(reason)
        receipt.updatedAt = now
        return (try? save(receipt)) != nil
    }

    /// No receipt (older helpers) counts as undecided; a forward to the lead counts as decided.
    private func isDecided(_ id: String) -> Bool {
        guard let receipt = externalReceipt(id: id) else { return false }
        return receipt.state != .received || receipt.reason != nil
    }
}
