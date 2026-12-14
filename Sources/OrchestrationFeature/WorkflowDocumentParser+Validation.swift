import Foundation

extension WorkflowDocumentParser {
    static func validate(_ document: WorkflowDocument) throws {
        guard document.schemaVersion == 1 else {
            throw WorkflowDocumentError.unsupportedVersion(document.schemaVersion)
        }
        try validateString(document.contractID, field: "contractID", maximum: 128)
        try validateString(document.revision, field: "revision", maximum: 128)
        guard document.criteria.count <= 128 else { throw WorkflowDocumentError.tooManyItems("criteria") }
        guard document.tasks.count <= 128 else { throw WorkflowDocumentError.tooManyItems("tasks") }
        guard document.evidence.count <= 64 else { throw WorkflowDocumentError.tooManyItems("evidence") }
        var ids: Set<String> = []
        for criterion in document.criteria {
            try validateString(criterion.id, field: "criterion.id", maximum: 128)
            try validateString(criterion.title, field: "criterion.title", maximum: 1000)
            guard ids.insert(criterion.id).inserted else { throw WorkflowDocumentError.duplicateID(criterion.id) }
        }
        let criterionIDs = ids
        for task in document.tasks {
            try validateString(task.id, field: "task.id", maximum: 128)
            guard ids.insert(task.id).inserted else { throw WorkflowDocumentError.duplicateID(task.id) }
        }
        let taskIDs = Set(document.tasks.map(\.id))
        for task in document.tasks {
            try validate(task, criterionIDs: criterionIDs, taskIDs: taskIDs)
        }
        try validateDependencies(document.tasks)
        for evidence in document.evidence {
            try validate(evidence)
        }
    }

    private static func validate(
        _ task: WorkflowDocument.Task, criterionIDs: Set<String>, taskIDs: Set<String>,
    ) throws {
        try validateString(task.title, field: "task.title", maximum: 1000)
        guard task.criterionIDs.count <= 128, task.dependencies.count <= 128 else {
            throw WorkflowDocumentError.tooManyItems("task.references")
        }
        try validateReferences(task.criterionIDs, allowed: criterionIDs, criteria: true)
        try validateReferences(task.dependencies, allowed: taskIDs, criteria: false)
        if let owner = task.ownerSessionID {
            guard owner.utf8.count == 36, UUID(uuidString: owner) != nil else {
                throw WorkflowDocumentError.invalidOwnerSession(task.id)
            }
        }
        try validateOptional(task.projectPath, field: "task.projectPath", maximum: 2000)
        try validateOptional(task.decision, field: "task.decision", maximum: 2000)
    }

    private static func validate(_ evidence: WorkflowDocument.Evidence) throws {
        try validateString(evidence.reference, field: "evidence.reference", maximum: 2000)
        try validateString(evidence.revision, field: "evidence.revision", maximum: 128)
        try validateOptional(evidence.candidate, field: "evidence.candidate", maximum: 240)
        try validateOptional(evidence.environment, field: "evidence.environment", maximum: 500)
        try validateOptional(evidence.summary, field: "evidence.summary", maximum: 2000)
        try validateOptional(evidence.attestation?.reference, field: "evidence.attestation.reference", maximum: 1000)
    }

    private static func validateReferences(_ ids: [String], allowed: Set<String>, criteria: Bool) throws {
        var seen: Set<String> = []
        for id in ids {
            try validateString(id, field: "task.reference", maximum: 128)
            guard allowed.contains(id) else {
                throw criteria ? WorkflowDocumentError.unknownCriterion(id) : WorkflowDocumentError
                    .unknownDependency(id)
            }
            guard seen.insert(id).inserted else { throw WorkflowDocumentError.duplicateID(id) }
        }
    }

    private static func validateDependencies(_ tasks: [WorkflowDocument.Task]) throws {
        // At most 128 tasks: repeated removal keeps the cycle check simple and bounded.
        var remaining = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, Set($0.dependencies)) })
        while !remaining.isEmpty {
            let ready = Set(remaining.filter(\.value.isEmpty).map(\.key))
            guard !ready.isEmpty else { throw WorkflowDocumentError.cyclicDependencies }
            for id in ready {
                remaining.removeValue(forKey: id)
            }
            for id in Array(remaining.keys) {
                remaining[id]?.subtract(ready)
            }
        }
    }

    private static func validateOptional(_ value: String?, field: String, maximum: Int) throws {
        if let value {
            try validateString(value, field: field, maximum: maximum)
        }
    }

    private static func validateString(_ value: String, field: String, maximum: Int) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.utf8.count <= maximum, !value.contains("\0") else {
            throw WorkflowDocumentError.invalidString(field)
        }
    }
}
