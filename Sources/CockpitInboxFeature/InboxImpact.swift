import CoreDomain
import Foundation

/// Pure work-graph inputs for `InboxImpact` (TC#235): active delegations, open board tickets and
/// open orchestration work packages. Built by AppShell from existing runtime data with zero I/O here.
public struct InboxImpactContext: Equatable, Sendable {
    public struct DelegationLink: Equatable, Sendable {
        public let id: String
        public let sessionID, requesterSessionID, workPackageID: String?
        public let dependsOn: [String]
        public let isOpen: Bool

        public init(
            id: String, sessionID: String? = nil, requesterSessionID: String? = nil,
            workPackageID: String? = nil, dependsOn: [String] = [], isOpen: Bool = true,
        ) {
            (self.id, self.sessionID, self.requesterSessionID) = (id, sessionID, requesterSessionID)
            (self.workPackageID, self.dependsOn, self.isOpen) = (workPackageID, dependsOn, isOpen)
        }

        /// Extracts links from receipts, including open `planTree` parts without a receipt yet.
        public static func from(_ receipts: [ExternalDelegationReceipt]) -> [Self] {
            var seen = Set<String>()
            var links = receipts.map { receipt -> Self in
                seen.insert(receipt.id)
                return Self(
                    id: receipt.id, sessionID: receipt.sessionID, requesterSessionID: receipt.requesterSessionID,
                    workPackageID: receipt.workPackageID?.rawValue.uuidString.lowercased(),
                    dependsOn: receipt.dependsOn ?? [], isOpen: isReceiptOpen(receipt),
                )
            }
            for receipt in receipts where isReceiptOpen(receipt) {
                for part in receipt.planTree ?? []
                    where part.decision == nil && seen.insert(part.delegationID).inserted {
                    links.append(Self(id: part.delegationID, dependsOn: part.dependsOn, isOpen: true))
                }
            }
            return links
        }

        public static func isReceiptOpen(_ receipt: ExternalDelegationReceipt) -> Bool {
            receipt.supersededBy == nil && receipt.stallClosedAt == nil
                && ![.reported, .declined, .forwarded].contains(receipt.state)
        }
    }

    public struct BoardTicketLink: Equatable, Sendable {
        public let issueID: String
        public let delegationID, sessionID: String?
        public let isOpen: Bool

        public init(issueID: String, delegationID: String? = nil, sessionID: String? = nil, isOpen: Bool = true) {
            (self.issueID, self.delegationID, self.sessionID, self.isOpen) = (issueID, delegationID, sessionID, isOpen)
        }
    }

    public struct WorkPackageLink: Equatable, Sendable {
        public let id, ownerSessionID: String
        public let dependencies: [String]
        public let isOpen: Bool

        public init(id: String, ownerSessionID: String, dependencies: [String] = [], isOpen: Bool = true) {
            (self.id, self.ownerSessionID, self.dependencies, self.isOpen) = (id, ownerSessionID, dependencies, isOpen)
        }

        public static func from(_ packages: [OrchestrationWorkPackage]) -> [Self] {
            packages.map { package in
                Self(
                    id: package.id.rawValue.uuidString.lowercased(),
                    ownerSessionID: package.owner.sessionID.rawValue.uuidString.lowercased(),
                    dependencies: package.dependencies.map { $0.rawValue.uuidString.lowercased() },
                    isOpen: ![.integrated, .verified, .failed, .cancelled].contains(package.status),
                )
            }
        }
    }

    public var delegations: [DelegationLink]
    public var boardTickets: [BoardTicketLink]
    public var workPackages: [WorkPackageLink]

    public init(
        delegations: [DelegationLink] = [],
        boardTickets: [BoardTicketLink] = [],
        workPackages: [WorkPackageLink] = [],
    ) {
        (self.delegations, self.boardTickets, self.workPackages) = (delegations, boardTickets, workPackages)
    }
}

/// Pure impact scoring and sorting for open inbox questions and decisions (TC#235 / 226-D).
public enum InboxImpact {
    private static let boardQuestionPrefix = "board-question|"

    /// Counts open orders, tickets and dependent work packages blocked by `entry` (without double counting).
    public static func blockedCount(for entry: InboxDecisionEntry, in context: InboxImpactContext) -> Int {
        if entry.kind == InboxOpenSet.boardKind {
            return boardEntryBlockedCount(for: entry, in: context)
        }
        guard let sessionID = normalized(entry.sessionID) else { return 0 }
        return blockedCount(forSessionID: sessionID, in: context)
    }

    /// Counts open orders, tickets and dependent work packages blocked by a waiting session.
    public static func blockedCount(forSessionID rawSessionID: String, in context: InboxImpactContext) -> Int {
        guard let sessionID = normalized(rawSessionID) else { return 0 }
        let openDelegations = context.delegations.filter(\.isOpen)
        let openTickets = context.boardTickets.filter(\.isOpen)
        let openPackages = context.workPackages.filter(\.isOpen)
        let openDelegationIDs = Set(openDelegations.map(\.id))

        var seeds = Set(openDelegations.compactMap { link -> String? in
            (normalized(link.sessionID) == sessionID || normalized(link.requesterSessionID) == sessionID)
                ? link.id : nil
        })
        var extraTickets = Set<String>()
        for ticket in openTickets where normalized(ticket.sessionID) == sessionID {
            if let delegationID = ticket.delegationID, openDelegationIDs.contains(delegationID) {
                seeds.insert(delegationID)
            } else if let issueID = normalized(ticket.issueID) {
                extraTickets.insert(issueID)
            }
        }
        let affectedDelegations = closure(seeds: seeds, edges: openDelegations.map { ($0.id, $0.dependsOn) })
        for ticket in openTickets {
            if let delegationID = ticket.delegationID, affectedDelegations.contains(delegationID),
               let issueID = normalized(ticket.issueID) {
                extraTickets.remove(issueID)
            }
        }
        let coveredPackages = Set(openDelegations.compactMap {
            affectedDelegations.contains($0.id) ? normalized($0.workPackageID) : nil
        })
        let extraPackages = uncountedPackages(
            forSession: sessionID, covered: coveredPackages, openPackages: openPackages,
        )
        return affectedDelegations.count + extraTickets.count + extraPackages.count
    }

    /// Annotates each entry with `blockedCount` and sorts highest impact first, waiting first, newest first.
    public static func prioritized(
        _ entries: [InboxDecisionEntry], in context: InboxImpactContext,
    ) -> [InboxDecisionEntry] {
        entries.map { entry in
            var copy = entry
            copy.blockedCount = blockedCount(for: entry, in: context)
            return copy
        }.sorted { lhs, rhs in
            let leftImpact = lhs.blockedCount ?? 0, rightImpact = rhs.blockedCount ?? 0
            if leftImpact != rightImpact {
                return leftImpact > rightImpact
            }
            let leftWaiting = lhs.status == "waiting", rightWaiting = rhs.status == "waiting"
            if leftWaiting != rightWaiting {
                return leftWaiting
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.eventID < rhs.eventID
        }
    }

    /// Visible waiting entries for the header („N warten auf dich“), excluding snoozed and YOLO-held ones.
    public static func waitingCount(_ entries: [InboxDecisionEntry], now: Date) -> Int {
        InboxOpenSet.visible(entries, now: now).count { $0.status == "waiting" }
    }

    /// Compact German label for a positive blocking count; nil for zero.
    public static func impactLabel(for count: Int) -> String? {
        guard count > 0 else { return nil }
        return count == 1 ? "1 Auftrag" : "\(count) Aufträge"
    }

    /// Extracts `"owner/repo#number"` (lowercased) from a mirrored board decision entry.
    public static func boardIssueID(for entry: InboxDecisionEntry) -> String? {
        if entry.eventID.hasPrefix(boardQuestionPrefix) {
            let rest = entry.eventID.dropFirst(boardQuestionPrefix.count)
            let raw = rest.lastIndex(of: ":").flatMap { $0 > rest.startIndex ? String(rest[..<$0]) : nil }
            return normalized(raw ?? String(rest))
        }
        guard let range = entry.body.range(of: ": ") else { return nil }
        let prefix = String(entry.body[..<range.lowerBound])
        return prefix.contains("#") ? normalized(prefix) : nil
    }

    private static func boardEntryBlockedCount(
        for entry: InboxDecisionEntry, in context: InboxImpactContext,
    ) -> Int {
        guard let issueID = boardIssueID(for: entry) else { return 1 }
        let openDelegations = context.delegations.filter(\.isOpen)
        let openDelegationIDs = Set(openDelegations.map(\.id))
        let matches = context.boardTickets.filter { $0.isOpen && normalized($0.issueID) == issueID }
        var seeds = Set(matches.compactMap(\.delegationID).filter(openDelegationIDs.contains))
        let sessions = Set(matches.compactMap { normalized($0.sessionID) })
        for link in openDelegations where normalized(link.sessionID).map(sessions.contains) == true {
            seeds.insert(link.id)
        }
        let affected = closure(seeds: seeds, edges: openDelegations.map { ($0.id, $0.dependsOn) })
        let covered = Set(openDelegations.compactMap { affected.contains($0.id) ? normalized($0.workPackageID) : nil })
        let openPackages = context.workPackages.filter(\.isOpen)
        let extraPackages = sessions.reduce(into: Set<String>()) { result, sid in
            result.formUnion(uncountedPackages(forSession: sid, covered: covered, openPackages: openPackages))
        }
        return max(1, (affected.isEmpty ? 1 : affected.count) + extraPackages.count)
    }

    private static func uncountedPackages(
        forSession sessionID: String, covered: Set<String>, openPackages: [InboxImpactContext.WorkPackageLink],
    ) -> Set<String> {
        let seeds = Set(openPackages.compactMap {
            normalized($0.ownerSessionID) == sessionID ? normalized($0.id) : nil
        })
        let edges = openPackages.compactMap { package -> (String, [String])? in
            normalized(package.id).map { ($0, package.dependencies.compactMap(normalized)) }
        }
        return closure(seeds: seeds, edges: edges).subtracting(covered)
    }

    private static func closure(seeds: Set<String>, edges: [(String, [String])]) -> Set<String> {
        guard !seeds.isEmpty else { return [] }
        var dependents: [String: [String]] = [:]
        for (child, parents) in edges {
            for parent in parents {
                dependents[parent, default: []].append(child)
            }
        }
        var visited = seeds
        var queue = Array(seeds)
        var head = 0
        while head < queue.count {
            let current = queue[head]
            head += 1
            for child in dependents[current] ?? [] where visited.insert(child).inserted {
                queue.append(child)
            }
        }
        return visited
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
