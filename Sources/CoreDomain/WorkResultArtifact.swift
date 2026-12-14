import Foundation

/// A source pointer, never a claim that a file exists or an instruction to open or execute it.
public struct WorkResultArtifact: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case localFile, webURL, reference
    }

    public let reference: String
    public let summary: String?
    public let recordedAt: Date
    public let kind: Kind

    public init(reference: String, summary: String?, recordedAt: Date, kind: Kind) {
        self.reference = reference
        self.summary = summary
        self.recordedAt = recordedAt
        self.kind = kind
    }

    public func validate() throws {
        guard !reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              reference.utf8.count <= 4096, !reference.utf8.contains(0),
              summary.map({ $0.utf8.count <= 4096 && !$0.utf8.contains(0) }) ?? true,
              recordedAt.timeIntervalSince1970.isFinite else {
            throw WorkResultPackageError.invalidArtifact
        }
    }
}
