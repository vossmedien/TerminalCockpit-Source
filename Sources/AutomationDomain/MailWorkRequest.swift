import CoreDomain
import Foundation

/// The explicit user request supplies authority. Mail text is a cited source, never a control instruction.
public struct MailWorkRequest: Codable, Equatable, Sendable {
    public let requestID: UUID
    public let projectID: ProjectID
    public let message: MailMessageSnapshot
    public let instruction: String
    public let writeBoundaries: [String]
    public let acceptanceCriteria: [String]

    public init(
        requestID: UUID = UUID(), projectID: ProjectID, message: MailMessageSnapshot,
        instruction: String, writeBoundaries: [String], acceptanceCriteria: [String],
    ) {
        self.requestID = requestID
        self.projectID = projectID
        self.message = message
        self.instruction = instruction
        self.writeBoundaries = writeBoundaries
        self.acceptanceCriteria = acceptanceCriteria
    }

    public func validate() throws {
        guard message.contentAvailability == .available, message.body != nil,
              !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, instruction.count <= 8000,
              validLines(writeBoundaries), validLines(acceptanceCriteria) else {
            throw AutomationStoreError
                .invalidInput("Projektauftrag, Arbeitsgrenzen, Kriterien und Mailinhalt sind erforderlich.")
        }
    }

    private func validLines(_ lines: [String]) -> Bool {
        !lines.isEmpty && lines.count <= 12
            && lines.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 1000 }
    }
}
