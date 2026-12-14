import CoreDomain
import CryptoKit
import Foundation

public enum WorkflowTaskBinding {
    /// An unresolved parallel Goal must invalidate acceptance, not pick the first stored row.
    static func goalRevisions(in tasks: [OrchestrationTask]) -> [OrchestrationSessionIdentity: String] {
        var revisions: [OrchestrationSessionIdentity: Set<String>] = [:]
        for task in tasks where !task.isArchived && task.source.kind == .nativeGoal {
            guard let owner = task.responsibleSession else { continue }
            revisions[owner, default: []].insert(
                "\(task.id.rawValue.uuidString):\(task.source.nativeGoalCreatedAt ?? -1)",
            )
        }
        return revisions.mapValues { values in
            (values.count == 1 ? "" : "ambiguous:") + values.sorted().joined(separator: ",")
        }
    }

    private struct Contract: Encodable {
        let taskID: OrchestrationTaskID
        let goalCreatedAt: Int64?
        let instructionRevision: UUID?
        let goal: String
        let projects: [String]
        let dependencies: [OrchestrationTaskID]
        let owner: OrchestrationSessionIdentity?
        let linkedGoalCreatedAt: Int64?
        let linkedGoalRevision: String?
        let sourceRevision: String?
        let criteria: [WorkflowCriterion]
        let packageContracts: [String]
        /// Omitted for legacy contracts so their persisted revision stays byte-identical.
        let quality: String?
    }

    public static func revision(
        task: OrchestrationTask, packages: [OrchestrationWorkPackage], linkedGoalRevision: String? = nil,
    ) -> String {
        let contract = Contract(
            taskID: task.id, goalCreatedAt: task.source.nativeGoalCreatedAt,
            instructionRevision: task.instructionRevision, goal: task.source.goal,
            projects: task.projectReferences.sorted(),
            dependencies: task.snapshot.dependencies.sorted { $0.rawValue.uuidString < $1.rawValue.uuidString },
            owner: task.workflow?.linkedSession ?? task.responsibleSession,
            linkedGoalCreatedAt: task.workflow?.linkedGoalCreatedAt, linkedGoalRevision: linkedGoalRevision,
            sourceRevision: task.workflow?.document?.contentRevision,
            criteria: criteria(task: task, packages: packages),
            packageContracts: packages.filter { $0.kind != .review }
                .sorted { $0.id.rawValue.uuidString < $1.id.rawValue.uuidString }
                .map { (try? WorkResultPackageProjection.semanticContractDigest($0)) ?? "invalid" },
            quality: WorkflowQualityGate.profile(for: task).contractToken,
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(contract) else { return "invalid" }
        return hex(SHA256.hash(data: data))
    }

    /// Lowercase hex without one `String(format:)` per byte; every companion tick revises each task.
    static func hex(_ digest: some Sequence<UInt8>) -> String {
        let digits = Array("0123456789abcdef".unicodeScalars)
        var result = ""
        for byte in digest {
            result.unicodeScalars.append(digits[Int(byte >> 4)])
            result.unicodeScalars.append(digits[Int(byte & 0x0F)])
        }
        return result
    }

    public static func criteria(task: OrchestrationTask, packages: [OrchestrationWorkPackage]) -> [WorkflowCriterion] {
        if let metadata = task.workflow, !metadata.criteria.isEmpty {
            return metadata.criteria
        }
        let own = task.snapshot.completionCriteria.enumerated().map {
            WorkflowCriterion(id: "AC-\($0.offset + 1)", title: $0.element)
        }
        let children = packages.filter { $0.kind != .review }
            .sorted { $0.id.rawValue.uuidString < $1.id.rawValue.uuidString }.flatMap { package in
                package.acceptanceCriteria.enumerated().map {
                    WorkflowCriterion(id: "\(package.id.rawValue.uuidString):AC-\($0.offset + 1)", title: $0.element)
                }
            }
        return own + children
    }
}
