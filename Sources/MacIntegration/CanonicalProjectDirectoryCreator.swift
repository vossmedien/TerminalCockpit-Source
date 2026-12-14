import Foundation
import ProjectFeature

/// Filesystem boundary for an explicitly user-directed Cockpit project folder request.
public actor CanonicalProjectDirectoryCreator: ProjectDirectoryCreating {
    public static let canonicalRootPath = "/Users/Shared/Projects"

    /// Read-only admission for registering an existing project. Call from outside the UI actor.
    public nonisolated static func isExistingCanonicalProjectPath(
        _ path: String,
        rootURL: URL = URL(fileURLWithPath: canonicalRootPath, isDirectory: true),
    ) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == path, !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return false }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            return false
        }
        let root = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        let target = root.appending(path: trimmed).standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        return target.path.hasPrefix(root.path + "/")
            && FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private let rootURL: URL

    public init(rootURL: URL = URL(
        fileURLWithPath: CanonicalProjectDirectoryCreator.canonicalRootPath, isDirectory: true,
    )) {
        self.rootURL = rootURL
    }

    public func create(_ request: ProjectDirectoryRequest) async throws -> ProjectDirectoryResult {
        try await create(request, authorize: {})
    }

    public func create(
        _ request: ProjectDirectoryRequest, authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> ProjectDirectoryResult {
        try await create(request, authorize: authorize, authorizeAsync: nil)
    }

    public func create(
        _ request: ProjectDirectoryRequest, authorize: @escaping @Sendable () throws -> Void,
        authorizeAsync: (@Sendable () async throws -> Void)?,
    ) async throws -> ProjectDirectoryResult {
        try await authorizeAsync?()
        try Task.checkCancellation()
        try authorize()
        let root = try canonicalDirectory(rootURL, unavailable: .rootUnavailable)
        let components = try pathComponents(for: request.relativePath)
        var candidate = root
        for (index, component) in components.enumerated() {
            try await authorizeAsync?()
            try Task.checkCancellation()
            try authorize()
            guard isInside(candidate.resolvingSymlinksInPath(), root: root) else {
                throw ProjectDirectoryCreationError.escapedRoot
            }
            candidate.append(path: component, directoryHint: .isDirectory)
            let isFinal = index == components.count - 1
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) {
                guard isDirectory.boolValue else { throw ProjectDirectoryCreationError.pathExistsAsFile }
                guard isInside(candidate.resolvingSymlinksInPath(), root: root) else {
                    throw ProjectDirectoryCreationError.escapedRoot
                }
                if isFinal {
                    guard request.registerExisting else {
                        throw ProjectDirectoryCreationError.existingDirectoryRequiresRegistration
                    }
                    return .init(directoryURL: candidate.resolvingSymlinksInPath(), wasCreated: false)
                }
                continue
            }
            try authorize()
            try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false)
            guard isInside(candidate.resolvingSymlinksInPath(), root: root) else {
                throw ProjectDirectoryCreationError.escapedRoot
            }
        }
        return .init(directoryURL: candidate.resolvingSymlinksInPath(), wasCreated: true)
    }

    private func canonicalDirectory(
        _ url: URL,
        unavailable: ProjectDirectoryCreationError,
    ) throws -> URL {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw unavailable
        }
        return canonical
    }

    private func pathComponents(for path: String) throws -> [String] {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ProjectDirectoryCreationError.emptyPath }
        guard !trimmed.hasPrefix("/") else { throw ProjectDirectoryCreationError.absolutePath }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            throw ProjectDirectoryCreationError.invalidPathComponent
        }
        return components
    }

    private func isInside(_ candidate: URL, root: URL) -> Bool {
        candidate.path == root.path || candidate.path.hasPrefix(root.path + "/")
    }
}
