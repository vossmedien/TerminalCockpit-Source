import Foundation
import ProjectFeature

public struct ProjectLocationResolver: ProjectLocationResolving, Sendable {
    public init() {}

    public func resolve(_ selectedURL: URL) throws -> ResolvedProjectLocation {
        let canonicalSelection = selectedURL.standardizedFileURL.resolvingSymlinksInPath()
        let fileManager = FileManager.default
        guard canonicalSelection.isFileURL else { throw ProjectLocationError.notAFileURL }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: canonicalSelection.path, isDirectory: &isDirectory) else {
            throw ProjectLocationError.missing
        }
        guard isDirectory.boolValue else { throw ProjectLocationError.notDirectory }
        guard fileManager.isReadableFile(atPath: canonicalSelection.path) else { throw ProjectLocationError.unreadable }

        let repositoryRoot = findRepositoryRoot(from: canonicalSelection)
        let root = repositoryRoot ?? canonicalSelection
        return ResolvedProjectLocation(
            selectedURL: canonicalSelection,
            rootURL: root,
            displayName: root.lastPathComponent,
            isRepository: repositoryRoot != nil,
        )
    }

    private func findRepositoryRoot(from selectedURL: URL) -> URL? {
        let fileManager = FileManager.default
        var candidate = selectedURL
        while true {
            if fileManager.fileExists(atPath: candidate.appending(path: ".git").path) {
                return candidate
            }
            guard candidate.path != "/" else { return nil }
            let parent = candidate.deletingLastPathComponent()
            guard !parent.path.isEmpty, parent.path.count < candidate.path.count else { return nil }
            candidate = parent
        }
    }
}
