import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// A line of delegations that carry the same work: a later delegation names its predecessor
/// (`continues`). Its persisted counter of the lead's open change requests per task class sets a
/// class floor for the next delegation (escalation instead of a third round in the same class).
/// The line stays this successor chain also with D3: a `plan_id` groups parallel work packages and
/// `depends_on` orders them, neither says that one delegation redoes another's rejected work.
public struct DelegationLine: Codable, Equatable, Sendable {
    public struct Member: Codable, Equatable, Sendable {
        public let delegationID: String
        public var taskClass: DelegationTaskClass?
        /// The lead's change requests on this delegation since its last accepted decision.
        public var changesRequested: Int
        /// The lead's latest decision on this delegation accepted it; earlier rounds no longer count.
        public var accepted: Bool
        /// Set when the Cockpit raised this delegation's class; carries the escalation context.
        public var escalation: DelegationEscalationBrief?

        public init(
            delegationID: String, taskClass: DelegationTaskClass?, changesRequested: Int = 0, accepted: Bool = false,
        ) {
            self.delegationID = delegationID
            self.taskClass = taskClass
            self.changesRequested = changesRequested
            self.accepted = accepted
        }
    }

    /// The line's first delegation; the key of the line.
    public let root: String
    public internal(set) var members: [Member]
    public internal(set) var updatedAt: Date

    public func member(_ id: String) -> Member? {
        members.first { $0.delegationID == id }
    }

    /// Open change requests in `taskClass`: accepted work and everything before it does not count.
    public func changesRequested(in taskClass: DelegationTaskClass) -> Int {
        let open = members.lastIndex(where: \.accepted).map { members.suffix(from: $0 + 1) } ?? members[...]
        return open.filter { $0.taskClass == taskClass }.reduce(0) { $0 + $1.changesRequested }
    }
}

/// What an escalated worker starts from: why the previous round failed and where it stands.
public struct DelegationEscalationBrief: Codable, Equatable, Sendable {
    public let previousDelegation: String
    public let fromClass: DelegationTaskClass
    public let toClass: DelegationTaskClass
    public let reviewFinding: String
    public let diffReference: String
    public let testOutput: [String]

    public init(
        previousDelegation: String, fromClass: DelegationTaskClass, toClass: DelegationTaskClass,
        reviewFinding: String, diffReference: String, testOutput: [String],
    ) {
        self.previousDelegation = previousDelegation
        self.fromClass = fromClass
        self.toClass = toClass
        self.reviewFinding = reviewFinding
        self.diffReference = diffReference
        self.testOutput = testOutput
    }
}

/// The escalation rule. Every class with at least `threshold` open change requests in the line sets a
/// floor one class higher; a further delegation runs at max(floor, requested class). A floor above the
/// highest class refuses instead of a further round. The floor comes from the rounds, not from the
/// newest member's class, so a declined escalated start does not lower it again.
public enum DelegationEscalation: Equatable, Sendable {
    case none
    /// `from`: the class whose rounds set the floor; `to`: the class the delegation runs in.
    case raise(from: DelegationTaskClass, to: DelegationTaskClass)
    case refuse(DelegationTaskClass)

    public static let threshold = 2
    static let ascending: [DelegationTaskClass] = [.mechanical, .routine, .demanding]

    public static func decide(_ line: DelegationLine?, requested: DelegationTaskClass? = nil) -> Self {
        guard let line, let from = ascending.last(where: { line.changesRequested(in: $0) >= threshold })
        else { return .none }
        guard let floor = next(above: from) else { return .refuse(from) }
        let target = requested.map { rank($0) > rank(floor) ? $0 : floor } ?? floor
        return .raise(from: from, to: target)
    }

    public static func next(above taskClass: DelegationTaskClass) -> DelegationTaskClass? {
        let index = rank(taskClass) + 1
        return index < ascending.count ? ascending[index] : nil
    }

    public static func rank(_ taskClass: DelegationTaskClass) -> Int {
        ascending.firstIndex(of: taskClass) ?? 0
    }

    /// The class a delegation without `task_class` is counted in, from its reasoning effort (an explicit
    /// model or the routing default): low efforts are mechanical, high ones demanding, the rest routine.
    /// Ceiling: effort names only; a model-aware mapping would come from the routing table.
    public static func inferredClass(reasoning: String?) -> DelegationTaskClass {
        switch reasoning?.lowercased() {
        case "none", "minimal", "low": .mechanical
        case "high", "xhigh", "max", "ultra": .demanding
        default: .routine
        }
    }
}
