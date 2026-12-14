import Foundation

/// A bounded snapshot of an explicitly requested local Markdown document.
public struct PresentationDocument: Equatable, Sendable {
    public static let maximumBytes = 64 * 1024
    public static let windowCharacters = 16384

    public let markdown: String
    public let revision: String
    public let windowIndex: Int
    public let hasNextWindow: Bool
    public let isTruncated: Bool
    public let revisionConflict: Bool
}

public struct PresentationReadRequest: Sendable {
    public let reference: String
    /// Trusted project/checkout root supplied by the application, never inferred from the reference.
    public let root: URL
    public let windowIndex: Int
    public let expectedRevision: String?

    public init(reference: String, root: URL, windowIndex: Int = 0, expectedRevision: String? = nil) {
        self.reference = reference
        self.root = root
        self.windowIndex = windowIndex
        self.expectedRevision = expectedRevision
    }

    public static func isMarkdownReference(_ reference: String) -> Bool {
        guard let path = localPath(reference) else { return false }
        return ["md", "markdown"].contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    static func localPath(_ reference: String) -> String? {
        guard !reference.isEmpty, reference.utf8.count <= 4096, !reference.utf8.contains(0) else { return nil }
        guard let url = URL(string: reference), url.scheme != nil else { return reference }
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              url.query == nil, url.fragment == nil else { return nil }
        return url.path
    }
}

public protocol PresentationDocumentReading: Sendable {
    func read(_ request: PresentationReadRequest) async throws -> PresentationDocument
}

public enum PresentationReadError: Error, Equatable, Sendable {
    case outsideScope, forbiddenPath, notMarkdown, notRegularFile, missing, unreadable, invalidUTF8
    case invalidWindow, changedDuringRead
}
