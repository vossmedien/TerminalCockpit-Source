import Foundation
import PersistenceAPI
import Synchronization

enum SessionWorkingDirectoryPath {
    static func canonicalURL(_ path: String) -> URL {
        canonical(URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true))
    }

    static func contains(_ candidate: URL, in root: URL) -> Bool {
        let candidatePath = canonical(candidate).path
        let rootPath = canonical(root).path
        return candidatePath == rootPath
            || (rootPath == "/" ? candidatePath.hasPrefix("/") : candidatePath.hasPrefix(rootPath + "/"))
    }

    static func relativeDisplayPath(_ path: String, projectRoot: String) -> String? {
        let candidate = standardizedURL(path)
        let root = standardizedURL(projectRoot)
        guard lexicallyContains(candidate, in: root), candidate.path != root.path else { return nil }
        return String(candidate.path.dropFirst(root.path.count + 1))
    }

    static func lexicallyContains(_ candidate: URL, in root: URL) -> Bool {
        let candidatePath = candidate.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        return candidatePath == rootPath
            || (rootPath == "/" ? candidatePath.hasPrefix("/") : candidatePath.hasPrefix(rootPath + "/"))
    }

    static func mostSpecificProject(
        containing workingDirectory: URL,
        projects: [PersistedProject],
    ) -> PersistedProject? {
        let candidatePath = canonical(workingDirectory).path
        var best: (project: PersistedProject, rootLength: Int)?
        for (project, rootPath) in zip(projects, canonicalRoots(projects)) {
            let matches = candidatePath == rootPath
                || (rootPath == "/" ? candidatePath.hasPrefix("/") : candidatePath.hasPrefix(rootPath + "/"))
            if matches, rootPath.count > (best?.rootLength ?? -1) {
                best = (project, rootPath.count)
            }
        }
        return best?.project
    }

    /// Where a takeover of a tile whose folder is gone continues: the nearest existing folder inside
    /// the project, or the project root for a folder outside it (a removed sibling worktree).
    /// `nil` when the folder still exists or the project folder is gone too.
    static func fallback(
        forMissing path: String, projectRoot: String, isDirectory: (String) -> Bool,
    ) -> String? {
        let missing = standardizedURL(path)
        let root = standardizedURL(projectRoot)
        guard !isDirectory(missing.path), isDirectory(root.path) else { return nil }
        var candidate = missing.deletingLastPathComponent()
        while lexicallyContains(candidate, in: root), candidate.path != root.path {
            if isDirectory(candidate.path) {
                return candidate.path
            }
            candidate = candidate.deletingLastPathComponent()
        }
        return root.path
    }

    /// Resolving symlinks costs file-system calls per path component; project matching resolves every
    /// session against every project on each status pass (main-thread hot path, 1584 profile). A
    /// resolution is reused for `resolutionLifetime`, so a symlink changed meanwhile shows after it.
    static func canonical(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        let key = standardized.path
        let now = ContinuousClock.now
        if let cached = resolutions.withLock({ $0[key] }), now - cached.at < resolutionLifetime {
            return URL(fileURLWithPath: cached.path, isDirectory: url.hasDirectoryPath)
        }
        let resolved = standardized.resolvingSymlinksInPath()
        // Ceiling: a folder created or relinked within the lifetime keeps its earlier resolution until
        // it expires; both sides of a comparison read the same cache, so they stay consistent.
        resolutions.withLock { cache in
            // Paths come from sessions and projects; clearing at this size bounds an unusual churn.
            if cache.count > 4096 {
                cache.removeAll()
            }
            cache[key] = (resolved.path, now)
        }
        return resolved
    }

    static let resolutionLifetime: Duration = .seconds(30)
    private static let resolutions = Mutex<[String: (path: String, at: ContinuousClock.Instant)]>([:])
    private static let roots = Mutex<(paths: [String], roots: [String], at: ContinuousClock.Instant)?>(nil)

    /// The projects' canonical roots, resolved once per project list and `resolutionLifetime` instead of
    /// once per candidate: the companion tick matched every session against every project, and after
    /// each expiry that was a multi-second burst on the main thread (sample of build 1616:
    /// `mostSpecificProject` ~18 % of it).
    private static func canonicalRoots(_ projects: [PersistedProject]) -> [String] {
        let paths = projects.map(\.canonicalPath), now = ContinuousClock.now
        if let cached = roots.withLock({ $0 }), cached.paths == paths, now - cached.at < resolutionLifetime {
            return cached.roots
        }
        let resolved = paths.map { canonicalURL($0).path }
        roots.withLock { $0 = (paths, resolved, now) }
        return resolved
    }

    static func standardizedURL(_ path: String) -> URL {
        URL(
            fileURLWithPath: (path as NSString).expandingTildeInPath,
            isDirectory: true,
        )
        .standardizedFileURL
    }
}
