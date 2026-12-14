import Foundation

/// One delegation of a lead as the bundling advice sees it (#353). `tickets` is empty for work without a
/// board ticket; `isWave` marks a `swarm_wave` request, whose ticket count is `tickets.count`.
public struct WaveBundlingCandidate: Codable, Equatable, Sendable {
    public var id: String
    public var tickets: [Int]
    public var isWave: Bool
    /// The requested mode when the ledger was written. `nil` keeps old ledger entries readable.
    public var executionMode: DelegationExecutionMode?
    public var ownedFiles: [String]
    public var createdAt: Date
    /// The requesting session (the lead's tile).
    public var requester: String
    /// The project folder the work starts in; the same lead, same repo and a short time make one group.
    public var repo: String

    public init(
        id: String, tickets: [Int], isWave: Bool, executionMode: DelegationExecutionMode? = nil,
        ownedFiles: [String], createdAt: Date, requester: String,
        repo: String,
    ) {
        self.id = id
        self.tickets = tickets
        self.isWave = isWave
        self.executionMode = executionMode
        self.ownedFiles = ownedFiles
        self.createdAt = createdAt
        self.requester = requester
        self.repo = repo
    }

    /// Old entries did not retain the mode. They retain their prior single/wave meaning but can never be
    /// reclassified as an acceptance order without an explicit stored value.
    public var effectiveExecutionMode: DelegationExecutionMode {
        executionMode ?? (isWave ? .swarmWave : .single)
    }

    var isSingleTicket: Bool {
        effectiveExecutionMode == .single && tickets.count == 1
    }
}

/// Pure decision: should the Cockpit suggest bundling a lead's single-ticket delegations into one
/// `swarm_wave`? It only advises; the delegation itself is always accepted (#353).
public struct WaveBundlingAdvice: Equatable, Sendable {
    public enum Verdict: Equatable, Sendable {
        /// The owned files are pairwise disjoint: one wave is possible.
        case bundle
        /// Two delegations share owned files: no bundling.
        case overlap(first: String, second: String)
    }

    /// Threshold including the new delegation.
    public static let threshold = 3
    public static let window: TimeInterval = 30 * 60

    /// The earlier delegations (ids) of the group, oldest first, without the new one.
    public let delegationIDs: [String]
    /// The group's tickets including the new one.
    public let tickets: [Int]
    public let verdict: Verdict

    /// Nil unless `new` is a single-ticket delegation and `recent` holds at least `threshold - 1` other single
    /// ones of the same requester and repo within `window` that are still open. The caller filters reported
    /// ones; waves, other leads, other repos, older ones and the same ticket never count.
    public static func advise(
        new: WaveBundlingCandidate, recent: [WaveBundlingCandidate], now: Date = Date(),
    ) -> WaveBundlingAdvice? {
        guard new.isSingleTicket, let newTicket = new.tickets.first else { return nil }
        let earlier = recent.filter {
            $0.id != new.id && $0.isSingleTicket && $0.requester == new.requester && $0.repo == new.repo
                && now.timeIntervalSince($0.createdAt) <= window && $0.createdAt <= now
                && $0.tickets.first != newTicket
        }.sorted { $0.createdAt < $1.createdAt }
        var seen: Set<Int> = [newTicket]
        let group = earlier.filter { seen.insert($0.tickets[0]).inserted }
        guard group.count + 1 >= threshold else { return nil }
        let all = group + [new]
        var verdict = Verdict.bundle
        search: for (index, first) in all.enumerated() {
            for second in all[(index + 1)...] where ownedFilesOverlap(first.ownedFiles, second.ownedFiles) {
                verdict = .overlap(first: first.id, second: second.id)
                break search
            }
        }
        return WaveBundlingAdvice(
            delegationIDs: group.map(\.id), tickets: group.map { $0.tickets[0] } + [newTicket], verdict: verdict,
        )
    }

    /// The Cockpit's own overlap rule (`DelegationContract.overlapping`): shared paths, folders, globs and `.`.
    public static func ownedFilesOverlap(_ left: [String], _ right: [String]) -> Bool {
        !DelegationContract.overlapping(left, right).isEmpty
    }

    /// The note appended to the `cockpit_delegate` answer.
    public var text: String {
        let list = tickets.map { "#\($0)" }.joined(separator: ", ")
        let earlier = delegationIDs.joined(separator: ", ")
        switch verdict {
        case .bundle:
            return "Bündelungshinweis: \(tickets.count) zusammengehörige Einzel-Delegationen derselben Session im "
                + "selben Projekt in 30 Minuten (frühere: \(earlier)); die owned_files sind disjunkt. "
                + "Vorschlag: zusammengehörige Tickets als eine Welle: tickets [\(list)] + execution_mode "
                + "swarm_wave (ein Worker, ein Bericht mit Ergebnis je Ticket). Dieser Auftrag wurde normal angenommen."
        case let .overlap(first, second):
            return "Bündelungshinweis: \(tickets.count) Einzel-Delegationen (\(list)) in 30 Minuten, aber keine "
                + "Bündelung, Überlappung der owned_files zwischen \(first) und \(second). Auftrag normal angenommen."
        }
    }
}
