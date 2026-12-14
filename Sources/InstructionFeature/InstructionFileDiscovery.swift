import Foundation

extension InstructionSnapshotBuilder {
    func discover(
        projectRoot: URL,
        workingDirectory: URL,
        globalRoot: URL?,
        fallbackFileNames: [String],
    ) -> Discovery {
        var files: [DiscoveredFile] = []
        var directories: [URL] = []
        if let globalRoot {
            directories.append(globalRoot)
            files += globalFiles(in: globalRoot)
        }
        for directory in projectDirectories(root: projectRoot, workingDirectory: workingDirectory) {
            directories.append(directory)
            files += projectFiles(in: directory, fallbackFileNames: fallbackFileNames)
        }
        return Discovery(
            sources: files,
            watchedDirectories: unique(directories.map { normalizedPath($0) }),
        )
    }

    func globalFiles(in directory: URL) -> [DiscoveredFile] {
        let candidates = ["AGENTS.override.md", "AGENTS.md"]
        var selected = false
        return candidates.compactMap { name in
            guard let signature = signature(directory.appending(path: name)) else { return nil }
            let expected = !selected && signature.size > 0
            if expected {
                selected = true
            }
            return DiscoveredFile(
                url: directory.appending(path: name),
                scope: .global,
                expected: expected,
                shadowed: selected && !expected && signature.size > 0,
                signature: signature,
            )
        }
    }

    func projectFiles(in directory: URL, fallbackFileNames: [String]) -> [DiscoveredFile] {
        let candidates = unique(["AGENTS.override.md", "AGENTS.md"] + fallbackFileNames)
        var foundCandidate = false
        return candidates.compactMap { name in
            guard let signature = signature(directory.appending(path: name)) else { return nil }
            let expected = !foundCandidate && signature.size > 0
            let shadowed = foundCandidate
            foundCandidate = true
            return DiscoveredFile(
                url: directory.appending(path: name),
                scope: .project,
                expected: expected,
                shadowed: shadowed,
                signature: signature,
            )
        }
    }

    func projectDirectories(root: URL, workingDirectory: URL) -> [URL] {
        guard isInside(workingDirectory, root: root) else { return [root] }
        var directories = [workingDirectory]
        var cursor = workingDirectory
        while normalizedPath(cursor) != normalizedPath(root) {
            let parent = cursor.deletingLastPathComponent()
            guard parent.path != cursor.path else { break }
            cursor = parent
            directories.append(cursor)
        }
        return directories.reversed()
    }
}
