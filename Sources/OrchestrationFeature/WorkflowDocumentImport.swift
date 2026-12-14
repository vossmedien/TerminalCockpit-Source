import CoreDomain
import Foundation

/// Stable document identity is looked up in the persisted source; no second tracking store.
enum WorkflowDocumentImport {
    static func tasks(
        read: WorkflowDocumentRead, previous: [OrchestrationTask],
        sessionLinks: [SessionID: OrchestrationSessionIdentity], goalLinks: [SessionID: Int64],
        goalRevisions: [OrchestrationSessionIdentity: String] = [:],
    ) -> [OrchestrationTask] {
        let existing = Dictionary(previous.filter { $0.workflow?.document?.contractID == read.document.contractID }
            .compactMap { task in task.workflow?.document.map { ($0.taskID, task) } }) { first, _ in first }
        let ids = Dictionary(uniqueKeysWithValues: read.document.tasks.map {
            ($0.id, existing[$0.id]?.id ?? OrchestrationTaskID())
        })
        var imported = read.document.tasks.compactMap { definition -> OrchestrationTask? in
            guard let taskID = ids[definition.id] else { return nil }
            var task = existing[definition.id] ?? OrchestrationTask(
                id: taskID,
                source: .init(kind: .explicitInstruction, reference: read.canonicalPath, goal: definition.title),
                snapshot: .init(revision: 0, capturedAt: Date()),
            )
            task.workflow = metadata(definition, task: task, read: read, links: sessionLinks, goals: goalLinks)
            task.source.goal = definition.title
            task.source.revision = read.contentRevision
            task.projectReferences = definition.projectPath.map { [$0] } ?? []
            task.snapshot.dependencies = definition.dependencies.compactMap { ids[$0] }
            // Imported evidence is bound to the task's semantic contract, not the document label.
            // Local review/manual evidence keeps its own revision and becomes stale on contract changes.
            stampImportedEvidence(
                &task, documentRevision: read.document.revision, goalRevisions: goalRevisions,
            )
            // Reloading definitions must preserve the reversible orphan archive until restore.
            if task.orphanArchive == nil {
                task.archivedAt = nil
            }
            return task
        }
        let importedIDs = Set(imported.map(\.id))
        for var removed in previous where !importedIDs.contains(removed.id) {
            if removed.archivedAt == nil {
                removed.archivedAt = Date()
            }
            imported.append(removed)
        }
        return imported
    }

    private static func metadata(
        _ definition: WorkflowDocument.Task, task: OrchestrationTask, read: WorkflowDocumentRead,
        links: [SessionID: OrchestrationSessionIdentity], goals: [SessionID: Int64],
    ) -> WorkflowTaskMetadata {
        let document = read.document
        let criteria = Dictionary(uniqueKeysWithValues: document.criteria.map { ($0.id, $0.title) })
        let sessionID = definition.ownerSessionID.flatMap(UUID.init(uuidString:)).map { SessionID(rawValue: $0) }
        let oldLink = task.workflow?.linkedSession
        let evidence = importedEvidence(document)
        let mergedEvidence = mergedEvidence(
            imported: evidence, local: task.workflow?.evidence ?? [],
        )
        return .init(
            document: .init(
                path: read.canonicalPath,
                contractID: document.contractID,
                taskID: definition.id,
                revision: document.revision,
                contentRevision: read.contentRevision,
            ),
            kind: WorkflowWorkKind(rawValue: document.kind.rawValue) ?? .code,
            criteria: definition.criterionIDs.compactMap { id in
                criteria[id].map { WorkflowCriterion(id: id, title: $0) }
            },
            assessments: task.workflow?.assessments ?? [], evidence: mergedEvidence,
            requestedSessionID: sessionID,
            linkedSession: sessionID.flatMap { links[$0] } ?? (oldLink?.sessionID == sessionID ? oldLink : nil),
            linkedGoalCreatedAt: sessionID.flatMap { goals[$0] }, decision: definition.decision,
            reportedStatus: definition.status.flatMap { WorkflowReportedStatus(rawValue: $0.rawValue) },
            risk: definition.risk ?? document.risk ?? task.workflow?.risk,
            securityRelevant: definition.securityRelevant ?? document.securityRelevant
                ?? task.workflow?.securityRelevant,
            visibleChange: definition.visibleChange ?? document.visibleChange ?? task.workflow?.visibleChange,
            acceptance: task.workflow?.acceptance,
        )
    }

    private static func stampImportedEvidence(
        _ task: inout OrchestrationTask, documentRevision: String,
        goalRevisions: [OrchestrationSessionIdentity: String],
    ) {
        let owner = task.workflow?.linkedSession ?? task.responsibleSession
        let linkedGoalRevision = owner.map { goalRevisions[$0] ?? "unavailable" }
        let contractRevision = WorkflowTaskBinding.revision(
            task: task, packages: [], linkedGoalRevision: linkedGoalRevision,
        )
        let importedEvidence = task.workflow?.evidence ?? []
        task.workflow?.evidence = importedEvidence.map { item in
            guard item.revision == documentRevision else { return item }
            var stamped = item
            stamped.revision = contractRevision
            return stamped
        }
    }

    private static func importedEvidence(_ document: WorkflowDocument) -> [WorkflowStageEvidence] {
        document.evidence.compactMap { item -> WorkflowStageEvidence? in
            guard let stage = WorkflowStage(rawValue: item.stage.rawValue) else { return nil }
            return .init(
                stage: stage, reference: item.reference, revision: item.revision,
                candidate: item.candidate, environment: item.environment, summary: item.summary,
                attestation: item.attestation,
            )
        }
    }

    private static func mergedEvidence(
        imported: [WorkflowStageEvidence], local: [WorkflowStageEvidence],
    ) -> [WorkflowStageEvidence] {
        let importedReferences = Set(imported.map { $0.stage.rawValue + "|" + $0.reference })
        return imported + local.filter {
            $0.attestation != nil && !importedReferences.contains($0.stage.rawValue + "|" + $0.reference)
        }
    }
}
