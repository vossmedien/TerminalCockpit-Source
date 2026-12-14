import CoreDomain
import Foundation

public enum WorkflowTaskPhase: String, CaseIterable, Sendable {
    case open, working, waiting, decision, acceptance, accepted, archived
}

/// Provenance describes the saved source, never whether the original work is finished.
public enum WorkflowTaskOrigin: String, Sendable {
    case nativeGoal, document, sessionAssignment, handover, deliveredInstruction, instruction
}

public struct WorkflowCriterionProjection: Identifiable, Sendable {
    public let definition: WorkflowCriterion
    public let key: String
    public let assessment: WorkflowCriterionAssessment?
    public let previousAssessment: WorkflowCriterionAssessment?
    public var id: String {
        definition.id
    }

    public var status: WorkflowCriterionStatus {
        assessment?.status ?? .open
    }
}

/// The same projection supplies portfolio rows, project filtering, counts and details.
public struct WorkflowTaskProjection: Identifiable, Sendable {
    public let task: OrchestrationTask
    public let packages: [OrchestrationWorkPackage]
    public let criteria: [WorkflowCriterionProjection]
    public let contractRevision: String
    public let phase: WorkflowTaskPhase
    public let linkedGoalRevision: String?
    public let quality: WorkflowQualityProfile
    public let acceptanceBlockers: [WorkflowAcceptanceBlocker]
    public var id: OrchestrationTaskID {
        task.id
    }

    public var qualityNotice: WorkflowQualityNotice? {
        quality.isClassified ? nil : .riskMissing
    }

    public var isAcceptable: Bool {
        acceptanceBlockers.isEmpty
    }

    public func hasCurrentEvidence(for stage: WorkflowStage) -> Bool {
        (task.workflow?.evidence ?? []).contains {
            $0.stage == stage && WorkflowQualityGate.isCurrent($0, contractRevision: contractRevision)
        }
    }

    public var owner: OrchestrationSessionIdentity? {
        task.workflow?.linkedSession ?? task.responsibleSession
    }

    public var passed: Int {
        criteria.count { $0.status == .passed }
    }

    public var decision: String? {
        task.workflow?.decision ?? task.snapshot.blocker?.requiredDecision
    }

    public var documentPath: String? {
        task.workflow?.document?.path
    }

    public var hasOrder: Bool {
        !task.source.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || documentPath != nil || !criteria.isEmpty || !packages.isEmpty
    }

    public var origin: WorkflowTaskOrigin {
        if documentPath != nil {
            return .document
        }
        if task.source.kind == .nativeGoal {
            return .nativeGoal
        }
        if !hasOrder {
            return .sessionAssignment
        }
        switch task.source.reference {
        case "handover": return .handover
        case "native-instruction": return .deliveredInstruction
        default: return .instruction
        }
    }

    public static func make(state: OrchestrationState) -> [Self] {
        let packages = Dictionary(grouping: state.workPackages, by: \.parentTaskID)
        let goals = WorkflowTaskBinding.goalRevisions(in: state.tasks)
        let rows = state.tasks.map { task in
            Self(
                task: task,
                packages: packages[task.id] ?? [],
                linkedGoalRevision:
                (task.workflow?.linkedSession ?? task.responsibleSession).map { goals[$0] ?? "unavailable" },
            )
        }
        let accepted = Set(rows.filter { $0.phase == .accepted }.map(\.id))
        return rows.map { row in
            guard !row.task.isArchived, row.phase != .decision,
                  row.task.snapshot.dependencies.contains(where: { !accepted.contains($0) }) else { return row }
            return Self(
                task: row.task,
                packages: row.packages,
                phaseOverride: .waiting,
                linkedGoalRevision: row.linkedGoalRevision,
            )
        }
    }

    public init(
        task: OrchestrationTask, packages: [OrchestrationWorkPackage], phaseOverride: WorkflowTaskPhase? = nil,
        linkedGoalRevision: String? = nil,
    ) {
        self.task = task
        self.packages = packages
        self.linkedGoalRevision = linkedGoalRevision
        let revision = WorkflowTaskBinding.revision(
            task: task, packages: packages, linkedGoalRevision: linkedGoalRevision,
        )
        contractRevision = revision
        let definitions = WorkflowTaskBinding.criteria(task: task, packages: packages)
        let namespace = task.workflow?.document.map { $0.path + "#" + $0.contractID }
            ?? task.id.rawValue.uuidString
        criteria = definitions.map { definition in
            let last = task.workflow?.assessments.last { $0.criterionID == definition.id }
            let current = last.flatMap { $0.contractRevision == revision ? $0 : nil }
            return .init(
                definition: definition,
                key: namespace + ":" + definition.id,
                assessment: current,
                previousAssessment: current == nil ? last : nil,
            )
        }
        quality = WorkflowQualityGate.profile(for: task)
        acceptanceBlockers = WorkflowQualityGate.blockers(
            task: task, criteria: criteria, contractRevision: revision,
        )
        phase = phaseOverride ?? WorkflowQualityGate.phase(
            task: task, packages: packages, blockers: acceptanceBlockers,
        )
    }

    public static func uniqueCriteria(in rows: [Self]) -> [WorkflowCriterionProjection] {
        var unique: [String: WorkflowCriterionProjection] = [:]
        for criterion in rows.flatMap(\.criteria) {
            // A shared criterion is passed only if every visible assignment agrees on its current assessment.
            if let previous = unique[criterion.key], previous.status != criterion.status {
                unique[criterion.key] = .init(
                    definition: criterion.definition, key: criterion.key, assessment: nil,
                    previousAssessment: criterion.assessment ?? previous.assessment,
                )
            } else if unique[criterion.key] == nil {
                unique[criterion.key] = criterion
            }
        }
        return unique.values.sorted { $0.key < $1.key }
    }
}
