import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

public enum SessionProjectMoveDestinationValidation {
    /// Registration and filesystem identity are renewed at the effect and persistence boundaries.
    /// External worktrees are deliberately not inferred to belong to a registered project.
    public static func validate(
        _ destination: SessionProjectMoveDestination, projects: [PersistedProject],
    ) throws {
        guard let project = projects.first(where: { $0.id == destination.projectID }),
              project.kind == .project, project.canonicalPath == destination.projectPath,
              canonical(destination.projectPath) == destination.projectPath,
              canonical(destination.workingDirectory) == destination.workingDirectory,
              destination.workingDirectory == destination.projectPath
              || destination.workingDirectory.hasPrefix(destination.projectPath + "/"),
              !URL(fileURLWithPath: destination.workingDirectory).pathComponents.contains(".git") else {
            throw SessionProjectMoveError.destinationChanged
        }
        for path in [destination.projectPath, destination.workingDirectory] {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue,
                  FileManager.default.isReadableFile(atPath: path),
                  FileManager.default.isExecutableFile(atPath: path) else {
                throw SessionProjectMoveError.destinationChanged
            }
        }
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
