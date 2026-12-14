import Foundation

/// Immutable package specification retained before a provisional CLI creates its first thread.
/// The instruction body remains solely in NativeInstructionRecord.text; this is recovery metadata.
public struct NativeInstructionWorkDraft: Codable, Equatable, Sendable {
    public let parentTaskID: OrchestrationTaskID
    public let workPackageID: OrchestrationWorkPackageID
    public let title: String
    /// The bounded user requirement used by the existing task model; excludes mail context and attachments.
    public let taskInstruction: String
    public let sourceReferences: [String]
    public let writeBoundaries: [String]
    public let dependencies: [OrchestrationWorkPackageID]
    public let acceptanceCriteria: [String]
    public let expectedReturn: String
    /// Present only for a read-only review package; nil keeps every legacy draft unchanged.
    public let isReview: Bool?

    public init(
        parentTaskID: OrchestrationTaskID, workPackageID: OrchestrationWorkPackageID,
        title: String, taskInstruction: String, sourceReferences: [String], writeBoundaries: [String],
        dependencies: [OrchestrationWorkPackageID] = [], acceptanceCriteria: [String],
        expectedReturn: String, isReview: Bool? = nil,
    ) {
        self.parentTaskID = parentTaskID
        self.workPackageID = workPackageID
        self.title = title
        self.taskInstruction = taskInstruction
        self.sourceReferences = sourceReferences
        self.writeBoundaries = writeBoundaries
        self.dependencies = dependencies
        self.acceptanceCriteria = acceptanceCriteria
        self.expectedReturn = expectedReturn
        self.isReview = isReview
    }

    public enum ValidationFailure: Error {
        case invalidMetadata
    }

    public func validate(allowEmptyWriteBoundaries: Bool = false) throws {
        guard validText(title, limit: 240), validText(taskInstruction, limit: 16000),
              validText(expectedReturn, limit: 2000),
              validLines(sourceReferences),
              allowEmptyWriteBoundaries || isReview == true || validLines(writeBoundaries),
              validLines(acceptanceCriteria),
              dependencies.count <= 12, Set(dependencies).count == dependencies.count,
              !dependencies.contains(workPackageID)
        else { throw ValidationFailure.invalidMetadata }
    }

    private func validLines(_ values: [String]) -> Bool {
        !values.isEmpty && values.count <= 12 && values.allSatisfy { validText($0, limit: 1000) }
    }

    private func validText(_ value: String, limit: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && value.count <= limit && value.utf8.count <= limit * 4 && !value.utf8.contains(0)
    }
}
