import CoreDomain
import Foundation

extension OrchestrationPrompt {
    struct WorkPackageContext: Encodable {
        struct Execution: Encodable {
            let threadID: String
            let nativeStatus: String?
            let model: String?
            let reasoningEffort: String?
            let observedAt: Date?
            let isFresh: Bool
        }

        let id: UUID
        let title: String
        let status: OrchestrationWorkPackageStatus
        let statusReason: String?
        let revision: Int
        let sourceReferences: [String]
        let writeBoundaries: [String]
        let dependencies: [UUID]
        let acceptanceCriteria: [String]
        let expectedReturn: String
        let evidence: [OrchestrationEvidenceReference]
        let activeExecution: Execution?

        init(_ package: OrchestrationWorkPackage) {
            id = package.id.rawValue
            title = String(package.title.prefix(240))
            status = package.status
            statusReason = package.statusReason.map { String($0.prefix(500)) }
            revision = package.revision
            sourceReferences = package.sourceReferences.prefix(4).map { String($0.prefix(300)) }
            writeBoundaries = package.writeBoundaries.prefix(4).map { String($0.prefix(300)) }
            dependencies = package.dependencies.prefix(8).map(\.rawValue)
            acceptanceCriteria = package.acceptanceCriteria.prefix(6).map { String($0.prefix(500)) }
            expectedReturn = String(package.expectedReturn.prefix(500))
            evidence = package.evidence.suffix(3).map {
                .init(reference: String($0.reference.prefix(500)), recordedAt: $0.recordedAt)
            }
            activeExecution = package.executions.first(where: { $0.threadID == package.activeExecutionThreadID })
                .map {
                    .init(
                        threadID: $0.threadID, nativeStatus: $0.nativeStatus,
                        model: $0.model, reasoningEffort: $0.reasoningEffort,
                        observedAt: $0.observedAt, isFresh: $0.isFresh,
                    )
                }
        }
    }
}
