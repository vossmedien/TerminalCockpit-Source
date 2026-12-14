import Darwin
import Foundation

/// Counts file-system changes per watched root – a checkout or its repository's Git directory – as a
/// monitor reports them (`GitCheckoutChangeMonitor`, FSEvents). A Git read is repeated only after a real
/// change: the caller keeps the `stamp` taken before its read and reads again once the stamp differs, so a
/// change during the read is never lost. A root nobody watches has no stamp: without a monitor, or after it
/// failed, every caller reads Git as before.
/// Ceiling: every event path is matched against the roots by walking its ancestors; fine for hundreds of
/// roots and the event bursts of a build. The roots and the folders above them are indexed once per
/// `watch`, not per event batch (1910: ~380 samples in `note`, TC#90).
public final class GitCheckoutChangeClock: @unchecked Sendable {
    public struct Stamp: Equatable, Sendable {
        fileprivate let generations: [Int]
    }

    private let lock = NSLock()
    private var generations: [String: Int] = [:]
    private var counter = 0
    private var index = RootIndex(roots: [])
    /// Root indexes built since launch; a change batch must not build one (TC#90).
    private(set) var indexBuilds = 0

    /// The watched roots and every folder above one of them.
    private struct RootIndex {
        let roots: Set<String>
        let above: Set<String>
        /// False when a root itself lies in a build folder; its events must all count then.
        let skipsBuildOutput: Bool

        init(roots: Set<String>) {
            self.roots = roots
            skipsBuildOutput = !roots.contains { GitCheckoutChangeClock.isBuildOutput($0 + "/") }
            above = Set(roots.flatMap { GitCheckoutChangeClock.selfAndAncestors(of: $0).dropFirst() })
        }
    }

    public init() {}

    /// Replaces the watched roots and returns them as they must be observed (real paths). A root watched
    /// anew starts a fresh generation, so no stamp from before can match it.
    @discardableResult
    public func watch(_ roots: Set<String>) -> Set<String> {
        let wanted = Set(roots.map(Self.real))
        return lock.withLock {
            generations = generations.filter { wanted.contains($0.key) }
            for root in wanted where generations[root] == nil {
                counter += 1
                generations[root] = counter
            }
            if index.roots != wanted {
                index = RootIndex(roots: wanted)
                indexBuilds += 1
            }
            return wanted
        }
    }

    /// Forgets every root: until the next `watch` nothing has a stamp and every caller reads Git.
    public func reset() {
        lock.withLock {
            generations = [:]
            index = RootIndex(roots: [])
        }
    }

    /// Counts a change for every root that contains one of `paths` (or lies below one of them).
    public func note(_ paths: [String]) {
        let index = lock.withLock { self.index }
        guard !index.roots.isEmpty else { return }
        var changed = Set<String>()
        // The files of one folder share its ancestors: each folder is looked up once per batch, not once per
        // file (2089: 2,370 of 4,398 samples in `note`, #356).
        var walked = Set<String>()
        for path in paths {
            // FSEvents hands bridged strings; one native copy keeps everything below off `NSString`.
            var path = path
            path.makeContiguousUTF8()
            path = Self.trimmed(path)
            guard !Self.isGitBookkeeping(path), !(index.skipsBuildOutput && Self.isBuildOutput(path)) else {
                continue
            }
            Self.walkUp(from: path) { folder in
                guard walked.insert(folder).inserted else { return false }
                if index.roots.contains(folder) {
                    changed.insert(folder)
                }
                return true
            }
            // A dropped-events or directory notice may name a folder that holds whole roots.
            if index.above.contains(path) {
                changed.formUnion(index.roots.filter { $0.hasPrefix(path + "/") })
            }
        }
        guard !changed.isEmpty else { return }
        lock.withLock {
            for root in changed where generations[root] != nil {
                counter += 1
                generations[root] = counter
            }
        }
    }

    /// The current generations of `roots`, nil when one of them is not watched.
    public func stamp(_ roots: [String]) -> Stamp? {
        let keys = roots.map(Self.real)
        return lock.withLock {
            var values: [Int] = []
            for key in keys {
                guard let value = generations[key] else { return nil }
                values.append(value)
            }
            return Stamp(generations: values)
        }
    }

    /// A checkout and its repository's Git directory, where refs, HEAD and a linked worktree's own state live
    /// (a commit or a moved default branch changes nothing in the working tree). Reads only the `.git` file.
    public static func roots(ofCheckout path: String) -> [String] {
        [path, gitDirectory(ofCheckout: path)]
    }

    static func gitDirectory(ofCheckout path: String) -> String {
        let checkout = URL(fileURLWithPath: path, isDirectory: true)
        let dotGit = checkout.appending(path: ".git")
        guard let text = try? String(contentsOf: dotGit, encoding: .utf8), text.hasPrefix("gitdir:") else {
            return dotGit.path
        }
        let own = URL(
            fileURLWithPath: text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines),
            relativeTo: checkout,
        )
        let common = (try? String(contentsOf: own.appending(path: "commondir"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let common, !common.isEmpty else { return own.standardizedFileURL.path }
        let base = URL(fileURLWithPath: own.path, isDirectory: true)
        return URL(fileURLWithPath: common, relativeTo: base).standardizedFileURL.path
    }

    /// Writes that cannot change a status or a ref by themselves: objects, reflogs, index refreshes (every
    /// `git status` without `--no-optional-locks` rewrites the index) and lock files. A commit or a staged
    /// removal also moves a ref or a working-tree file, which counts.
    static func isGitBookkeeping(_ path: String) -> Bool {
        guard has(path, "/.git/") else { return false }
        return has(path, "/.git/objects/") || has(path, "/.git/logs/") || path.hasSuffix(".lock")
            || path.hasSuffix("/index")
    }

    /// Contents of a SwiftPM or Xcode build folder inside a checkout: a build writes thousands of them, and
    /// both folders are ignored by Git in practice. The folder itself still counts when it appears or goes.
    /// Ceiling: in a checkout that tracks or leaves such a folder unignored, its contents no longer move the
    /// stamp; every answer kept by it (parallel-work hint, worker clean/dirty state) then lags until another
    /// change in that checkout. Removing a worktree still runs Git without `--force`, so nothing is lost.
    static func isBuildOutput(_ path: String) -> Bool {
        has(path, "/.build/") || has(path, "/DerivedData/")
    }

    /// Whether `path` holds the ASCII `part`, compared byte for byte. With Foundation imported, `contains`
    /// on a string is an NSString range search: 60 % of `note` in build 2011 for every event path (W4).
    static func has(_ path: String, _ part: StaticString) -> Bool {
        var path = path
        return path.withUTF8 { bytes in
            memmem(bytes.baseAddress, bytes.count, part.utf8Start, part.utf8CodeUnitCount) != nil
        }
    }

    /// `path` and every folder above it, without the file-system root.
    static func selfAndAncestors(of path: String) -> [String] {
        var result: [String] = []
        walkUp(from: path) { folder in
            result.append(folder)
            return true
        }
        return result
    }

    /// Visits `path` and every folder above it, nearest first, until `visit` returns false.
    private static func walkUp(from path: String, _ visit: (String) -> Bool) {
        guard visit(path) else { return }
        var end = path.utf8.endIndex
        while let slash = path.utf8[..<end].lastIndex(of: UInt8(ascii: "/")), slash > path.utf8.startIndex {
            guard visit(String(path[..<slash])) else { return }
            end = slash
        }
    }

    static func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return trimmed(path) }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func trimmed(_ path: String) -> String {
        path.utf8.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// A Git answer per key that stays valid while the stamp of its checkouts is unchanged and, with a `net`,
/// at most that long (a remote ref or a missed event shows no local change).
public struct GitUnchangedAnswers<Value: Sendable>: Sendable {
    private var answers: [String: (stamp: GitCheckoutChangeClock.Stamp, at: Date, value: Value)] = [:]
    public let net: TimeInterval?

    public init(net: TimeInterval? = nil) {
        self.net = net
    }

    public func answer(for key: String, stamp: GitCheckoutChangeClock.Stamp?, now: Date) -> Value? {
        guard let stamp, let known = answers[key], known.stamp == stamp else { return nil }
        guard let net else { return known.value }
        return now.timeIntervalSince(known.at) < net ? known.value : nil
    }

    /// `stamp` is the one taken before the read; without one nothing is kept.
    public mutating func record(_ value: Value, for key: String, stamp: GitCheckoutChangeClock.Stamp?, at: Date) {
        answers[key] = stamp.map { ($0, at, value) }
    }

    public mutating func forget(_ key: String) {
        answers[key] = nil
    }

    public mutating func retain(_ keys: Set<String>) {
        answers = answers.filter { keys.contains($0.key) }
    }
}
