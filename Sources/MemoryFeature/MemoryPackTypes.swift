import Foundation

public struct MemorySearchMatch: Codable, Equatable, Sendable {
    public let path: String
    public let line: Int
    public let excerpt: String
    /// Only for notes that declare `covers`; nil leaves the encoded match unchanged.
    public let staleness: MemoryStaleness?

    public init(path: String, line: Int, excerpt: String, staleness: MemoryStaleness? = nil) {
        self.path = path
        self.line = line
        self.excerpt = excerpt
        self.staleness = staleness
    }
}

public struct MemoryReadExcerpt: Codable, Equatable, Sendable {
    public let path: String
    public let startLine: Int
    public let endLine: Int
    /// Lines in the readable window; larger than `endLine` means the caller saw only a part. A byte cut
    /// reports the counted prefix, so this can be a lower bound while `truncated` is set.
    public let totalLines: Int
    /// More content follows, either as further lines or because the file was cut at a byte limit.
    public let truncated: Bool
    /// First line a follow-up read should ask for; nil once the end was reached.
    public let nextStartLine: Int?
    public let content: String
    /// Only for notes that declare `covers`; nil leaves the encoded excerpt unchanged.
    public let staleness: MemoryStaleness?

    public init(
        path: String,
        startLine: Int,
        endLine: Int,
        totalLines: Int? = nil,
        truncated: Bool? = nil,
        content: String,
        staleness: MemoryStaleness? = nil,
    ) {
        let total = max(totalLines ?? endLine, endLine)
        let isTruncated = truncated ?? (endLine < total)
        self.path = path
        self.startLine = startLine
        self.endLine = endLine
        self.totalLines = total
        self.truncated = isTruncated
        nextStartLine = isTruncated ? endLine + 1 : nil
        self.content = content
        self.staleness = staleness
    }
}

public enum MemoryPackRepositoryError: LocalizedError, Equatable {
    case invalidRoot
    case invalidPath
    case fileUnavailable
    case fileTooLarge

    public var errorDescription: String? {
        switch self {
        case .invalidRoot: String(localized: "Der freigegebene Memory-Root ist ungültig.", bundle: .main)
        case .invalidPath: String(localized: "Der Pfad liegt nicht im freigegebenen Memory-Root.", bundle: .main)
        case .fileUnavailable: String(localized: "Die Memory-Datei ist nicht verfügbar.", bundle: .main)
        case .fileTooLarge: String(localized: "Die Memory-Datei überschreitet das sichere Leselimit.", bundle: .main)
        }
    }
}
