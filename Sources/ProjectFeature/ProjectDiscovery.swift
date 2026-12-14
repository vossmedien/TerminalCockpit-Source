import Foundation

/// Finds project folders below a root: every directory with a Git checkout (`.git` folder or
/// worktree file), without descending into it. Hidden, underscore-prefixed, archive and build
/// folders are skipped.
public enum ProjectDiscovery {
    static let skipped: Set<String> = ["node_modules", "vendor", "build", "DerivedData", "Pods", "Archiv"]

    public static func repositories(under root: URL, maxDepth: Int = 5, limit: Int = 500) -> [URL] {
        let files = FileManager.default
        var found: [URL] = []
        var queue: [(url: URL, depth: Int)] = [(root, 0)]
        while !queue.isEmpty, found.count < limit {
            let (folder, depth) = queue.removeFirst()
            if depth > 0, files.fileExists(atPath: folder.appendingPathComponent(".git").path) {
                found.append(folder)
                continue
            }
            guard depth < maxDepth,
                  let children = try? files.contentsOfDirectory(
                      at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles],
                  )
            else { continue }
            for child in children where isCandidateFolder(child) {
                queue.append((child, depth + 1))
            }
        }
        return found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private static func isCandidateFolder(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard !name.hasPrefix("_"), !skipped.contains(name),
              (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        else { return false }
        return true
    }
}
