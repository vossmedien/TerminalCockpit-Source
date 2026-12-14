import CryptoKit
import Foundation

/// Resolves `covers` specs against a project repository and hashes the covered files.
///
/// Ceiling: at most `maxFiles` covered files of `maxFileBytes` each and `maxEntriesVisited` directory
/// entries per wildcard spec are examined; a cut is reported (`omittedPaths`), never hidden. Hashes are
/// cached per path, mtime and size for the lifetime of the process, so repeated reads re-hash only
/// changed files. Upgrade path if repositories outgrow this: stamp a directory-level digest instead.
struct MemoryCoversResolver {
    static let maxFiles = 64
    static let maxFileBytes = 1_048_576
    static let maxEntriesVisited = 20000
    static let maxReportedPaths = 8

    struct Resolution {
        /// Repo-relative path -> 16-hex content hash; paths in `unreadable` have no entry.
        var hashes: [String: String] = [:]
        var unreadable: [String] = []
        var truncated = false
    }

    let base: URL

    init(base: URL) {
        self.base = base.standardizedFileURL.resolvingSymlinksInPath()
    }

    func resolve(specs: [String]) -> Resolution {
        var result = Resolution()
        for spec in specs {
            for path in expand(spec: spec, truncated: &result.truncated) {
                guard result.hashes[path] == nil, !result.unreadable.contains(path) else { continue }
                guard result.hashes.count + result.unreadable.count < Self.maxFiles else {
                    result.truncated = true
                    continue
                }
                if let hash = hash(of: path) {
                    result.hashes[path] = hash
                } else {
                    result.unreadable.append(path)
                }
            }
        }
        return result
    }

    func staleness(for declaration: MemoryCoversDeclaration) -> MemoryStaleness {
        let resolution = resolve(specs: declaration.specs)
        let cap = Self.maxReportedPaths
        let changed = resolution.hashes.filter { declaration.stamp[$0.key] != $0.value }.keys.sorted()
        let vanished = declaration.stamp.keys.filter {
            resolution.hashes[$0] == nil && !resolution.unreadable.contains($0)
        }.sorted()
        let unreadable = resolution.unreadable.sorted()
        let omitted = [changed, vanished, unreadable].reduce(0) { $0 + max(0, $1.count - cap) }
        let unstamped = declaration.stamp.isEmpty
        let stale = unstamped || !changed.isEmpty || !vanished.isEmpty || !unreadable.isEmpty || resolution.truncated
        return MemoryStaleness(
            stale: stale,
            reason: unstamped ? "unstamped" : (stale ? "changed" : "current"),
            changedPaths: Array(changed.prefix(cap)),
            missingPaths: Array(vanished.prefix(cap)),
            unreadablePaths: Array(unreadable.prefix(cap)),
            omittedPaths: omitted + (resolution.truncated ? 1 : 0),
        )
    }

    private func expand(spec: String, truncated: inout Bool) -> [String] {
        let components = spec.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !spec.hasPrefix("/"), !components.isEmpty, !components.contains(".."), !components.contains(".")
        else { return [] }
        guard let firstWild = components.firstIndex(where: { $0.contains("*") }) else {
            return [components.joined(separator: "/")]
        }
        let directory = components[..<firstWild].reduce(base) { $0.appending(path: $1, directoryHint: .isDirectory) }
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
        ) else { return [] }
        var matches: [String] = []
        var visited = 0
        for case let url as URL in enumerator {
            visited += 1
            guard visited <= Self.maxEntriesVisited else {
                truncated = true
                break
            }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let relative = Array(url.standardizedFileURL.pathComponents.dropFirst(base.pathComponents.count))
            if Self.matches(relative, pattern: components) {
                matches.append(relative.joined(separator: "/"))
            }
        }
        return matches.sorted()
    }

    /// `*` matches within one path segment, `**` any number of segments.
    static func matches(_ path: [String], pattern: [String]) -> Bool {
        guard let head = pattern.first else { return path.isEmpty }
        if head == "**" {
            let rest = Array(pattern.dropFirst())
            return (0 ... path.count).contains { matches(Array(path.dropFirst($0)), pattern: rest) }
        }
        guard let first = path.first, segment(first, matches: head) else { return false }
        return matches(Array(path.dropFirst()), pattern: Array(pattern.dropFirst()))
    }

    private static func segment(_ name: String, matches pattern: String) -> Bool {
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1 else { return name == pattern }
        guard let prefix = parts.first, let suffix = parts.last,
              name.hasPrefix(prefix), name.hasSuffix(suffix), name.count >= prefix.count + suffix.count
        else { return false }
        var remainder = name.dropFirst(prefix.count).dropLast(suffix.count)
        for middle in parts.dropFirst().dropLast() where !middle.isEmpty {
            guard let found = remainder.range(of: middle) else { return false }
            remainder = remainder[found.upperBound...]
        }
        return true
    }

    private func hash(of relativePath: String) -> String? {
        let resolved = base.appending(path: relativePath).standardizedFileURL.resolvingSymlinksInPath()
        // The covered file must stay inside the repository, also through symlinks.
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard resolved.path.hasPrefix(base.path + "/"),
              let values = try? resolved.resourceValues(forKeys: keys),
              values.isRegularFile == true, let size = values.fileSize, size <= Self.maxFileBytes
        else { return nil }
        let key = "\(resolved.path)|\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(size)"
        if let cached = Self.cache.value(for: key) {
            return cached
        }
        guard let data = try? Data(contentsOf: resolved) else { return nil }
        let digest = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
        Self.cache.set(digest, for: key)
        return digest
    }

    private static let cache = HashCache()
}

/// Process-wide hash memo. Ceiling: entries are never evicted; the file cap bounds growth per note and
/// a server process lives for one session.
private final class HashCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func value(for key: String) -> String? {
        lock.withLock { values[key] }
    }

    func set(_ value: String, for key: String) {
        lock.withLock { values[key] = value }
    }
}
