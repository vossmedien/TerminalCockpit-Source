import AutomationDomain
import CoreDomain
import Foundation

struct MailWorkRequestDraft {
    private let requestID = UUID()
    let message: MailMessageSnapshot
    var projectID: ProjectID?
    var instruction = ""
    var boundaries = ""
    var criteria = ""

    var canSubmit: Bool {
        guard projectID != nil, message.contentAvailability == .available, message.body != nil else { return false }
        return !instruction.trimmed.isEmpty && !lines(boundaries).isEmpty && !lines(criteria).isEmpty
    }

    func request() throws -> MailWorkRequest {
        guard let projectID else { throw AutomationStoreError.invalidInput("Ein Projekt ist erforderlich.") }
        let request = MailWorkRequest(
            requestID: requestID, projectID: projectID, message: message, instruction: instruction.trimmed,
            writeBoundaries: lines(boundaries), acceptanceCriteria: lines(criteria),
        )
        try request.validate()
        return request
    }

    private func lines(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map(\.trimmed).filter { !$0.isEmpty }
    }
}

private extension String {
    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
