import Foundation

public enum WorkflowMetadataError: Error, LocalizedError, Sendable {
    case invalid
    public var errorDescription: String? {
        "Workflow-Metadaten sind ungültig oder überschreiten ihre Grenzen."
    }
}

public extension WorkflowTaskMetadata {
    func validate() throws {
        guard criteria.count <= 128, assessments.count <= 256, evidence.count <= 64,
              Set(criteria.map(\.id)).count == criteria.count,
              criteria.allSatisfy({ valid($0.id, limit: 160) && valid($0.title, limit: 1000) }),
              assessments.allSatisfy({
                  valid($0.criterionID, limit: 160) && valid($0.contractRevision, limit: 128)
                      && valid($0.candidate, limit: 240) && valid($0.environment, limit: 500)
                      && valid($0.evidenceReference, limit: 2000) && valid($0.summary, limit: 2000)
              }),
              evidence.allSatisfy({
                  valid($0.reference, limit: 2000) && valid($0.revision, limit: 128)
                      && ($0.candidate.map { valid($0, limit: 240) } ?? true)
                      && ($0.environment.map { valid($0, limit: 500) } ?? true)
                      && ($0.summary.map { valid($0, limit: 2000) } ?? true)
                      && ($0.attestation?.reference.map { valid($0, limit: 1000) } ?? true)
              }), decision.map({ valid($0, limit: 2000) }) ?? true,
              acceptance.map({
                  valid($0.acceptedBy, limit: 240) && valid($0.candidate, limit: 240)
                      && valid($0.note, limit: 2000) && valid($0.contractRevision, limit: 128)
              }) ?? true
        else { throw WorkflowMetadataError.invalid }
        if let document {
            guard valid(document.path, limit: 2000), document.path.hasPrefix("/"),
                  valid(document.contractID, limit: 128), valid(document.taskID, limit: 128),
                  valid(document.revision, limit: 128), valid(document.contentRevision, limit: 128)
            else { throw WorkflowMetadataError.invalid }
        }
    }

    private func valid(_ value: String, limit: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= limit
            && !value.unicodeScalars.contains { $0.value == 0 }
    }
}
