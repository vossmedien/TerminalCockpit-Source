import Foundation

/// A session's checkout as Git sees it right now: branch, whether it is a worktree of its own
/// and which files it changes, uncommitted or untracked.
public struct CheckoutStatus: Equatable, Sendable {
    public let topLevel: String
    /// Shared by all worktrees of one repository.
    public let commonDirectory: String
    /// nil on a detached HEAD.
    public let branch: String?
    /// A linked worktree (`git worktree add`), not the repository's main checkout.
    public let isLinkedWorktree: Bool
    /// Paths relative to `topLevel`, sorted.
    public let changedFiles: [String]

    public init(
        topLevel: String, commonDirectory: String, branch: String?, isLinkedWorktree: Bool, changedFiles: [String],
    ) {
        self.topLevel = topLevel
        self.commonDirectory = commonDirectory
        self.branch = branch
        self.isLinkedWorktree = isLinkedWorktree
        self.changedFiles = changedFiles
    }
}

/// Reads checkouts without taking Git's optional locks, so a look never gets in the way of the
/// session that works there; each call ends after `timeout`.
public enum CheckoutStatusProbe {
    public static func status(of directory: String, timeout: TimeInterval = 4) -> CheckoutStatus? {
        let locate = ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir"]
        let lines = run(directory, locate, timeout: timeout).map { text($0).split(separator: "\n").map(String.init) }
        guard let lines, lines.count == 3,
              let porcelain = run(
                  directory, ["status", "--porcelain=v1", "-z", "--untracked-files=normal"], timeout: timeout,
              )
        else { return nil }
        let branch = run(directory, ["symbolic-ref", "--quiet", "--short", "HEAD"], timeout: timeout)
            .map(text).flatMap { $0.isEmpty ? nil : $0 }
        return CheckoutStatus(
            topLevel: lines[0], commonDirectory: lines[2], branch: branch,
            isLinkedWorktree: standardized(lines[1]) != standardized(lines[2]),
            changedFiles: changedPaths(porcelain),
        )
    }

    /// Git's common directory, shared by a repository's main checkout and all its linked worktrees.
    public static func commonDirectory(of directory: String, timeout: TimeInterval = 4) -> String? {
        let output = run(directory, ["rev-parse", "--path-format=absolute", "--git-common-dir"], timeout: timeout)
        return output.map(text).flatMap { $0.isEmpty ? nil : standardized($0) }
    }

    /// The status of several folders at once; a folder without Git (or whose Git does not answer
    /// in time) has none.
    public static func statuses(of directories: [String], timeout: TimeInterval = 4) -> [String: CheckoutStatus] {
        let unique = Array(Set(directories))
        let results = StatusCollector()
        DispatchQueue.concurrentPerform(iterations: unique.count) { index in
            if let status = status(of: unique[index], timeout: timeout) {
                results.add(unique[index], status)
            }
        }
        return results.statuses
    }

    /// Paths from `git status --porcelain=v1 -z`: "XY path", a rename or copy followed by its origin.
    static func changedPaths(_ porcelain: Data) -> [String] {
        let tokens = porcelain.split(separator: 0, omittingEmptySubsequences: true)
            .compactMap { String(bytes: $0, encoding: .utf8) }
        var paths = Set<String>()
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            guard token.count > 3 else { continue }
            let code = token.prefix(2)
            paths.insert(String(token.dropFirst(3)))
            if code.contains("R") || code.contains("C") {
                index += 1
            }
        }
        return paths.sorted()
    }

    private static func text(_ data: Data) -> String {
        (String(bytes: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func run(_ directory: String, _ arguments: [String], timeout: TimeInterval) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory, "--no-optional-locks"] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        guard (try? process.run()) != nil else { return nil }
        let reader = PipeReader(output.fileHandleForReading)
        guard exited.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        return reader.data(waiting: 1)
    }
}

/// Reads a pipe to its end on another thread, so a large output cannot block the writer.
private final class PipeReader: @unchecked Sendable {
    private let lock = NSLock()
    private let finished = DispatchSemaphore(value: 0)
    private var collected = Data()
    private var completed = false
    private var failed = false

    init(_ handle: FileHandle) {
        // Keep concurrent checkout probes from blocking the queue needed to drain their pipes.
        handle.readabilityHandler = { [self] handle in
            guard !lock.withLock({ completed }) else { return }
            do {
                if let data = try handle.read(upToCount: 65536), !data.isEmpty {
                    lock.withLock { collected.append(data) }
                } else {
                    finish(handle, failed: false)
                }
            } catch { finish(handle, failed: true) }
        }
    }

    private func finish(_ handle: FileHandle, failed: Bool) {
        let first = lock.withLock {
            guard !completed else { return false }
            completed = true
            self.failed = failed
            return true
        }
        guard first else { return }
        handle.readabilityHandler = nil
        try? handle.close()
        finished.signal()
    }

    func data(waiting seconds: TimeInterval) -> Data? {
        guard finished.wait(timeout: .now() + seconds) == .success else { return nil }
        return lock.withLock { failed ? nil : collected }
    }
}

private final class StatusCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [String: CheckoutStatus] = [:]

    func add(_ directory: String, _ status: CheckoutStatus) {
        lock.withLock { collected[directory] = status }
    }

    var statuses: [String: CheckoutStatus] {
        lock.withLock { collected }
    }
}
