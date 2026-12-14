import Foundation

public struct ResolvedProjectLocation: Equatable, Sendable {
    public let selectedURL: URL
    public let rootURL: URL
    public let displayName: String
    public let isRepository: Bool

    public init(selectedURL: URL, rootURL: URL, displayName: String, isRepository: Bool) {
        self.selectedURL = selectedURL
        self.rootURL = rootURL
        self.displayName = displayName
        self.isRepository = isRepository
    }
}

public protocol ProjectLocationResolving: Sendable {
    func resolve(_ selectedURL: URL) throws -> ResolvedProjectLocation
}

public enum ProjectLocationError: Error, Equatable, Sendable {
    case missing
    case notAFileURL
    case notDirectory
    case unreadable
}
