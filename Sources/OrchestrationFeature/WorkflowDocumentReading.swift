import Foundation

public protocol WorkflowDocumentReading: Sendable {
    func read(at url: URL) async throws -> WorkflowDocumentRead
}

public struct WorkflowDocumentRead: Equatable, Sendable {
    public let document: WorkflowDocument
    /// Provided by the authorized reader, never by JSON inside the document.
    public let canonicalPath: String
    /// SHA256 of the exact contract JSON bytes; detects edits that retain the declared revision.
    public let contentRevision: String

    public init(document: WorkflowDocument, canonicalPath: String, contentRevision: String) {
        self.document = document
        self.canonicalPath = canonicalPath
        self.contentRevision = contentRevision
    }
}
