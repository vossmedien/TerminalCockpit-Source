import CoreDomain
import Foundation

public struct OrchestrationWorkPackageDraft: Sendable {
    public let title: String
    public let sourceReferences: [String]
    public let writeBoundaries: [String]
    public let dependencies: [OrchestrationWorkPackageID]
    public let acceptanceCriteria: [String]
    public let expectedReturn: String
    public let status: OrchestrationWorkPackageStatus
    public let statusReason: String?
    public let newEvidenceReferences: [String]
    public let activeChildThreadID: String?

    public init(
        title: String, sourceReferences: [String], writeBoundaries: [String],
        dependencies: [OrchestrationWorkPackageID] = [],
        acceptanceCriteria: [String], expectedReturn: String,
        status: OrchestrationWorkPackageStatus, statusReason: String?,
        newEvidenceReferences: [String], activeChildThreadID: String?,
    ) {
        self.title = title
        self.sourceReferences = sourceReferences
        self.writeBoundaries = writeBoundaries
        self.dependencies = dependencies
        self.acceptanceCriteria = acceptanceCriteria
        self.expectedReturn = expectedReturn
        self.status = status
        self.statusReason = statusReason
        self.newEvidenceReferences = newEvidenceReferences
        self.activeChildThreadID = activeChildThreadID
    }
}
