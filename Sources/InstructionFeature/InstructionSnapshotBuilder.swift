import Foundation

public struct InstructionSnapshotBuilder: Sendable {
    struct DiscoveredFile {
        let url: URL
        let scope: InstructionSourceScope
        let expected: Bool
        let shadowed: Bool
        let signature: InstructionFileSignature
    }

    struct Discovery {
        let sources: [DiscoveredFile]
        let watchedDirectories: [String]
    }

    public init() {}

    public func projectRoot(for workingDirectory: URL) -> URL {
        var cursor = normalized(workingDirectory)
        var visited = Set<String>()
        for _ in 0 ..< 128 {
            guard visited.insert(cursor.path).inserted else { break }
            if FileManager.default.fileExists(atPath: cursor.appending(path: ".git").path) {
                return cursor
            }
            let parent = cursor.deletingLastPathComponent()
            guard parent.path != cursor.path else { break }
            cursor = parent
        }
        return normalized(workingDirectory)
    }

    public func make(
        projectRoot: URL,
        workingDirectory: URL,
        globalRoot: URL? = nil,
        runtimePaths: [String]? = nil,
        fallbackFileNames: [String] = [],
        now: Date = Date(),
    ) -> InstructionSnapshot {
        let project = normalized(projectRoot)
        let working = normalized(workingDirectory)
        let global = globalRoot.map(normalized)
        let discovery = discover(
            projectRoot: project,
            workingDirectory: working,
            globalRoot: global,
            fallbackFileNames: fallbackFileNames,
        )
        let verification = runtimePaths.map {
            makeVerification(paths: $0, discovered: discovery.sources, at: now)
        }
        return reconcile(
            projectRoot: project,
            workingDirectory: working,
            globalRoot: global,
            discovery: discovery,
            verification: verification,
            now: now,
        )
    }

    public func refresh(_ snapshot: InstructionSnapshot, now: Date = Date()) -> InstructionSnapshot {
        let project = URL(fileURLWithPath: snapshot.projectRoot, isDirectory: true)
        let working = URL(fileURLWithPath: snapshot.workingDirectory, isDirectory: true)
        let global = snapshot.globalRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let discovery = discover(
            projectRoot: project,
            workingDirectory: working,
            globalRoot: global,
            fallbackFileNames: [],
        )
        return reconcile(
            projectRoot: project,
            workingDirectory: working,
            globalRoot: global,
            discovery: discovery,
            verification: snapshot.verification,
            now: now,
        )
    }
}
