import CoreDomain
import Foundation

/// Overall acceptance of a parent task, derived from its work packages and never persisted.
/// Only `verified` counts; a demoted package (e.g. `resultSubmitted` after a contract change)
/// immediately reopens it. Cancelling an autonomous package alone does not waive its obligation.
public enum OrchestrationWorkPackageAcceptance: Equatable, Sendable {
    public struct Blocker: Encodable, Equatable, Sendable {
        public let packageID: UUID
        public let title: String
        public let status: OrchestrationWorkPackageStatus
        public let reason: String?
    }

    /// No package in scope.
    case none
    case pending(verified: Int, total: Int)
    case blocked(verified: Int, total: Int, blockers: [Blocker])
    case accepted(total: Int)

    public init(
        parentTaskID: OrchestrationTaskID, packages: [OrchestrationWorkPackage],
        decisions: [OrchestrationDecision] = [],
    ) {
        let taskDecisions = decisions.filter { $0.taskID == parentTaskID }
        let related = Self.relatedPackages(for: parentTaskID, in: packages, taskDecisions: taskDecisions)
        self.init(parentTaskID: parentTaskID, relatedPackages: related, taskDecisions: taskDecisions)
    }

    init(
        parentTaskID: OrchestrationTaskID,
        relatedPackages: [OrchestrationWorkPackage],
        taskDecisions: [OrchestrationDecision],
    ) {
        let obligations = taskDecisions.filter {
            $0.taskID == parentTaskID && $0.independentWork != nil && $0.independentWork?.state != .cancelled
        }
        let requiredIDs = Set(obligations.compactMap { $0.independentWork?.workPackageID })
        let scoped = relatedPackages.filter {
            requiredIDs.contains($0.id) || ($0.parentTaskID == parentTaskID && $0.status != .cancelled)
        }
        let missing = requiredIDs.subtracting(Set(scoped.map(\.id))).count
        let total = scoped.count + missing
        guard total > 0 else { self = .none; return }
        let verified = Self.verifiedCount(in: scoped, obligations: obligations)
        let blockers = Self.blockers(in: scoped)
        if !blockers.isEmpty {
            self = .blocked(verified: verified, total: total, blockers: blockers)
        } else if verified == total {
            self = .accepted(total: total)
        } else {
            self = .pending(verified: verified, total: total)
        }
    }

    private static func verifiedCount(
        in scoped: [OrchestrationWorkPackage], obligations: [OrchestrationDecision],
    ) -> Int {
        var obligationsByPackage: [OrchestrationWorkPackageID: [OrchestrationDecision]] = [:]
        for decision in obligations {
            if let packageID = decision.independentWork?.workPackageID {
                obligationsByPackage[packageID, default: []].append(decision)
            }
        }
        return scoped.count { package in
            guard package.status == .verified else { return false }
            return (obligationsByPackage[package.id] ?? []).allSatisfy { accepts(package, decision: $0) }
        }
    }

    private static func blockers(in scoped: [OrchestrationWorkPackage]) -> [Blocker] {
        scoped.filter { [.failed, .blocked, .cancelled].contains($0.status) }.map {
            Blocker(
                packageID: $0.id.rawValue, title: String($0.title.prefix(240)), status: $0.status,
                reason: $0.statusReason.map { String($0.prefix(500)) },
            )
        }
    }

    private static func accepts(
        _ package: OrchestrationWorkPackage, decision: OrchestrationDecision,
    ) -> Bool {
        guard let obligation = decision.independentWork, obligation.state == .goalConfirmed,
              obligation.receipt?.hasOwnGoal == true,
              let receipt = obligation.receipt?.nativeInstruction,
              let result = package.resultPackage else { return false }
        return receipt.target.sessionID != decision.target.sessionID
            && receipt.target.accountID == decision.target.accountID
            && receipt.target.projectID == decision.target.projectID
            && receipt.observedThreadID != decision.target.threadID
            && package.parentTaskID == obligation.ownerTaskID
            && package.owner.accountID == receipt.target.accountID
            && package.owner.projectID == receipt.target.projectID
            && package.owner.sessionID == receipt.target.sessionID
            && package.owner.threadID == receipt.observedThreadID
            && package.sourceReferences == obligation.work.sources
            && package.acceptanceCriteria == obligation.work.contract.acceptanceCriteria
            && package.writeBoundaries == obligation.work.contract.ownedFiles
            && package.expectedReturn == obligation.work.expectedReturn
            && result.source.target == receipt.target
            && result.source.receiptID == receipt.receiptID && result.source.intentID == receipt.intentID
            && result.source.threadID == receipt.observedThreadID && result.source.turnID == receipt.nativeTurnID
            && WorkResultPackageReferences.matchesCurrentContract(result, package: package)
    }

    /// Groups related packages once for every task, preserving the input order of `packages`.
    static func groupRelatedPackages(
        in packages: [OrchestrationWorkPackage],
        decisions: [OrchestrationDecision],
    ) -> [OrchestrationTaskID: [OrchestrationWorkPackage]] {
        var decisionTasksByPackageID: [OrchestrationWorkPackageID: [OrchestrationTaskID]] = [:]
        for decision in decisions {
            if let packageID = decision.independentWork?.workPackageID {
                decisionTasksByPackageID[packageID, default: []].append(decision.taskID)
            }
        }
        var grouped: [OrchestrationTaskID: [OrchestrationWorkPackage]] = [:]
        for package in packages {
            grouped[package.parentTaskID, default: []].append(package)
            if let extraTasks = decisionTasksByPackageID[package.id] {
                var seen: Set<OrchestrationTaskID> = [package.parentTaskID]
                for taskID in extraTasks where seen.insert(taskID).inserted {
                    grouped[taskID, default: []].append(package)
                }
            }
        }
        return grouped
    }

    /// Presentation includes historical packages; acceptance separately filters waived obligations.
    static func relatedPackages(
        for parentTaskID: OrchestrationTaskID, in packages: [OrchestrationWorkPackage],
        decisions: [OrchestrationDecision],
    ) -> [OrchestrationWorkPackage] {
        relatedPackages(
            for: parentTaskID, in: packages, taskDecisions: decisions.filter { $0.taskID == parentTaskID },
        )
    }

    private static func relatedPackages(
        for parentTaskID: OrchestrationTaskID, in packages: [OrchestrationWorkPackage],
        taskDecisions: [OrchestrationDecision],
    ) -> [OrchestrationWorkPackage] {
        let childIDs = Set(taskDecisions.compactMap { $0.independentWork?.workPackageID })
        return packages.filter { $0.parentTaskID == parentTaskID || childIDs.contains($0.id) }
    }

    /// Missing autonomous packages remain obligations in both prompts and completion gates.
    static func reported(
        for parentTaskID: OrchestrationTaskID, in packages: [OrchestrationWorkPackage],
        decisions: [OrchestrationDecision] = [],
    ) -> Self? {
        let acceptance = Self(parentTaskID: parentTaskID, packages: packages, decisions: decisions)
        return acceptance == .none ? nil : acceptance
    }

    static func reported(
        for parentTaskID: OrchestrationTaskID,
        relatedPackages: [OrchestrationWorkPackage],
        taskDecisions: [OrchestrationDecision],
    ) -> Self? {
        let acceptance = Self(
            parentTaskID: parentTaskID, relatedPackages: relatedPackages, taskDecisions: taskDecisions,
        )
        return acceptance == .none ? nil : acceptance
    }

    public var isAccepted: Bool {
        if case .accepted = self {
            return true
        }
        return false
    }
}

extension OrchestrationWorkPackageAcceptance: Encodable {
    private enum CodingKeys: String, CodingKey {
        case state, verified, total, blockers
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try container.encode("none", forKey: .state)
        case let .pending(verified, total):
            try container.encode("pending", forKey: .state)
            try container.encode(verified, forKey: .verified)
            try container.encode(total, forKey: .total)
        case let .blocked(verified, total, blockers):
            try container.encode("blocked", forKey: .state)
            try container.encode(verified, forKey: .verified)
            try container.encode(total, forKey: .total)
            try container.encode(blockers, forKey: .blockers)
        case let .accepted(total):
            try container.encode("accepted", forKey: .state)
            try container.encode(total, forKey: .total)
            try container.encode(total, forKey: .verified)
        }
    }
}
