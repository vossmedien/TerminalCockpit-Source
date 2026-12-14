import CoreDomain
import Foundation
import PersistenceAPI

enum ProjectReachability {
    /// Which of the paths exist, read off the main thread.
    static func existingPaths(_ paths: Set<String>) async -> Set<String> {
        await Task.detached(priority: .utility) {
            paths.filter { FileManager.default.fileExists(atPath: $0) }
        }.value
    }

    static func reachableIDs(in projects: [PersistedProject]) async -> Set<ProjectID> {
        await Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            return Set(projects.compactMap { project in
                var isDirectory: ObjCBool = false
                let reachable = fileManager.fileExists(
                    atPath: project.canonicalPath,
                    isDirectory: &isDirectory,
                )
                    && isDirectory.boolValue
                    && fileManager.isReadableFile(atPath: project.canonicalPath)
                return reachable ? project.id : nil
            })
        }.value
    }
}
