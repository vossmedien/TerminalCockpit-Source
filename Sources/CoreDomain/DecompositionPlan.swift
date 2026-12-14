import Foundation

/// One part of a lead's decomposition (SPAR-AC-5, D4). It carries exactly the fields the
/// delegation contract already asks for, so the plan is checked, not described a second time.
public struct DecompositionTask: Equatable, Sendable {
    public var delegationID: String
    /// The one plan all parts of the same order share; optional for a single task.
    public var planID: String?
    public var acceptanceCriteria: [String]
    public var ownedFiles: [String]
    public var nonGoals: [String]
    public var stopCondition: String?
    /// Earlier parts of the same plan this one waits for.
    public var dependsOn: [String]
    /// False when an already recorded part's contract could not be read (no work package): the part
    /// still belongs to the plan, but its fields are unknown rather than missing.
    public var contractKnown: Bool

    public init(
        delegationID: String, planID: String? = nil, acceptanceCriteria: [String] = [], ownedFiles: [String] = [],
        nonGoals: [String] = [], stopCondition: String? = nil, dependsOn: [String] = [],
        contractKnown: Bool = true,
    ) {
        self.delegationID = delegationID
        self.planID = planID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.acceptanceCriteria = acceptanceCriteria
        self.ownedFiles = ownedFiles
        self.nonGoals = nonGoals
        self.stopCondition = stopCondition?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.dependsOn = dependsOn
        self.contractKnown = contractKnown
    }
}

/// Why a decomposition was refused. Each case names what is missing and the concrete next step,
/// so the lead can split smaller instead of running one expensive worker (D4).
public enum DecompositionRefusal: Equatable, Sendable, Error, LocalizedError {
    /// More than one part without one plan: the parts could not be told apart later.
    case missingPlanID(count: Int)
    /// Parts of one order where only some name the plan.
    case mixedPlanMembership(delegation: String)
    case incompleteTask(delegation: String, fields: [String])
    case overlappingFiles(first: String, second: String, files: [String])
    case unknownDependency(delegation: String, dependency: String)
    case selfDependency(delegation: String)

    public var errorDescription: String? {
        switch self {
        case let .missingPlanID(count):
            "Zerlegung: \(count) Teilaufträge ohne plan_id. Einen Plan nennen oder den Auftrag als einen "
                + "Teilauftrag führen."
        case let .mixedPlanMembership(delegation):
            "Zerlegung: Teilauftrag \(delegation) nennt keinen plan_id, die übrigen schon. Alle Teile "
                + "desselben Auftrags brauchen denselben Plan."
        case let .incompleteTask(delegation, fields):
            "Zerlegung: Teilauftrag \(delegation) ist unvollständig (\(fields.joined(separator: ", "))). "
                + "Diese Felder entscheiden, ob der Teil einzeln abnehmbar ist."
        case let .overlappingFiles(first, second, files):
            "Zerlegung: \(first) und \(second) besitzen dieselben Dateien "
                + "(\(files.joined(separator: ", "))). Die Teile müssen disjunkt sein oder nacheinander laufen."
        case let .unknownDependency(delegation, dependency):
            "Zerlegung: \(delegation) wartet auf \(dependency), das nicht zu diesem Plan gehört. "
                + "Nur frühere Teile desselben Plans sind zulässig."
        case let .selfDependency(delegation):
            "Zerlegung: \(delegation) wartet auf sich selbst."
        }
    }
}

/// The decomposition contract a bound lead's delegations must meet (SPAR-AC-5). Pure value logic:
/// the caller supplies the parts of one plan, the rule names the first concrete violation.
public enum DecompositionContract {
    /// From this many parts of one order a plan is mandatory: one part is a task, several are a plan.
    public static let planRequiredFrom = 2

    /// The fields a lead must name for every part; empty when the part is complete or unreadable.
    public static func missingFields(_ task: DecompositionTask) -> [String] {
        guard task.contractKnown else { return [] }
        return [
            task.acceptanceCriteria.isEmpty ? "Abnahmekriterien" : nil,
            task.ownedFiles.isEmpty ? "eigene Dateien" : nil,
            task.nonGoals.isEmpty ? "Nicht-Ziele" : nil,
            task.stopCondition?.isEmpty != false ? "Stop-Bedingung" : nil,
        ].compactMap(\.self)
    }

    /// Checks every part of one order: one plan, complete parts, disjoint owned files, and
    /// dependencies only on earlier parts. Returns the first refusal, or nil.
    public static func check(_ tasks: [DecompositionTask]) -> DecompositionRefusal? {
        let unique = deduplicated(tasks)
        if let refusal = planRefusal(unique) {
            return refusal
        }
        for task in unique {
            let fields = missingFields(task)
            guard fields.isEmpty else { return .incompleteTask(delegation: task.delegationID, fields: fields) }
        }
        if let refusal = overlapRefusal(unique) {
            return refusal
        }
        return dependencyRefusal(unique)
    }

    /// True when `later` waits on `earlier`, directly or through the plan's chain: those two never
    /// write at the same time, so sharing owned files is no collision.
    static func runsAfter(_ later: DecompositionTask, _ earlier: DecompositionTask, all tasks: [DecompositionTask])
        -> Bool {
        let byID = Dictionary(tasks.map { ($0.delegationID, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var pending = later.dependsOn
        while let next = pending.popLast() {
            guard seen.insert(next).inserted else { continue }
            if next == earlier.delegationID {
                return true
            }
            pending += byID[next]?.dependsOn ?? []
        }
        return false
    }

    private static func deduplicated(_ tasks: [DecompositionTask]) -> [DecompositionTask] {
        var seen = Set<String>()
        return tasks.filter { seen.insert($0.delegationID).inserted }
    }

    /// One task needs no plan; several need the same one, and none may be left out.
    private static func planRefusal(_ tasks: [DecompositionTask]) -> DecompositionRefusal? {
        let named = tasks.filter { !($0.planID ?? "").isEmpty }
        if tasks.count >= planRequiredFrom, named.count != tasks.count {
            guard named.isEmpty else {
                return .mixedPlanMembership(delegation: tasks.first { ($0.planID ?? "").isEmpty }?.delegationID ?? "")
            }
            return .missingPlanID(count: tasks.count)
        }
        guard Set(named.compactMap(\.planID)).count <= 1 else {
            return .mixedPlanMembership(delegation: named.dropFirst().first?.delegationID ?? "")
        }
        return nil
    }

    private static func overlapRefusal(_ tasks: [DecompositionTask]) -> DecompositionRefusal? {
        for (index, task) in tasks.enumerated() {
            for later in tasks[(index + 1)...] {
                // Two parts that wait for one another run one after the other: no collision.
                guard !runsAfter(later, task, all: tasks), !runsAfter(task, later, all: tasks) else { continue }
                let shared = DelegationContract.overlapping(task.ownedFiles, later.ownedFiles)
                guard shared.isEmpty else {
                    return .overlappingFiles(
                        first: task.delegationID, second: later.delegationID, files: shared,
                    )
                }
            }
        }
        return nil
    }

    private static func dependencyRefusal(_ tasks: [DecompositionTask]) -> DecompositionRefusal? {
        let ids = Set(tasks.map(\.delegationID))
        for task in tasks {
            if task.dependsOn.contains(task.delegationID) {
                return .selfDependency(delegation: task.delegationID)
            }
            if let unknown = task.dependsOn.first(where: { !ids.contains($0) }) {
                return .unknownDependency(delegation: task.delegationID, dependency: unknown)
            }
        }
        return nil
    }

    /// The receipt's order tree: plan → parts, each with state, owned files and dependency.
    public static func planTree(_ tasks: [DecompositionTask], planID: String) -> [PlanTreeEntry] {
        tasks.filter { $0.planID == planID }.map {
            PlanTreeEntry(
                delegationID: $0.delegationID, ownedFiles: $0.ownedFiles, dependsOn: $0.dependsOn,
            )
        }
    }
}

/// One line of the receipt's order tree (SPAR-AC-5): which part, which files, what it waits for.
public struct PlanTreeEntry: Codable, Equatable, Sendable {
    public var delegationID: String
    public var state: String?
    public var taskClass: String?
    public var ownedFiles: [String]
    public var dependsOn: [String]
    public var decision: String?

    public init(
        delegationID: String, state: String? = nil, taskClass: String? = nil, ownedFiles: [String] = [],
        dependsOn: [String] = [], decision: String? = nil,
    ) {
        self.delegationID = delegationID
        self.state = state
        self.taskClass = taskClass
        self.ownedFiles = ownedFiles
        self.dependsOn = dependsOn
        self.decision = decision
    }
}
