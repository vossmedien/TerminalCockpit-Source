import Foundation

public enum GitWorktreeError: Error, LocalizedError, Equatable {
    case gitFailed(String)
    case invalidPlan
    case pathCollision(String)
    case branchCollision(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPlan:
            String(localized: "Der gespeicherte Worktreeplan ist ungültig.", bundle: .main)
        case let .pathCollision(path):
            String(localized: "Der geplante Worktreepfad ist bereits belegt: \(path)", bundle: .main)
        case let .branchCollision(branch):
            String(localized: "Der geplante Worktreebranch ist bereits belegt: \(branch)", bundle: .main)
        case let .gitFailed(output):
            String(localized: "Der Git-Worktree konnte nicht angelegt werden: \(output)", bundle: .main)
        }
    }
}

/// A separate checkout for parallel work in one repository, created next to it as a sibling
/// folder `<Repository>-<name>` on a new branch `cockpit/<name>` from the current HEAD.
public enum GitWorktrees {
    /// Adding or removing a worktree writes or deletes a full checkout. vsmBooking's 6,927 files
    /// (576 MB) took 46 s on a loaded Mac, so a 30 s kill aborted three worker starts mid-checkout.
    /// The adapter's ceiling keeps such a start bounded without failing it.
    static let checkoutTimeout: TimeInterval = 300

    /// Immutable location only: the existing native launch journal persists its path/branch.
    public struct Plan: Equatable, Sendable {
        public let repository: URL
        public let directory: URL
        public let branch: String

        /// Reconstruct an exact saved location without allocating a new path or branch.
        public init(repository: URL, directory: URL, branch: String) throws {
            let root = repository.standardizedFileURL
            let target = directory.standardizedFileURL
            let prefix = root.lastPathComponent + "-"
            let suffix = target.lastPathComponent.dropFirst(prefix.count)
            guard repository.isFileURL, directory.isFileURL, !root.lastPathComponent.isEmpty,
                  target.deletingLastPathComponent() == root.deletingLastPathComponent(),
                  target.lastPathComponent.hasPrefix(prefix), !suffix.isEmpty,
                  suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                  branch == "cockpit/" + String(suffix) else { throw GitWorktreeError.invalidPlan }
            self.repository = root
            self.directory = target
            self.branch = branch
        }
    }

    /// Whether a worker's folder is still there; read off the main thread.
    public static func exists(_ path: String) async -> Bool {
        await Task.detached(priority: .utility) { FileManager.default.fileExists(atPath: path) }.value
    }

    public static func create(in repository: URL, name: String, executor: any GitCommandExecuting) async throws -> URL {
        try await createWithBranch(in: repository, name: name, executor: executor).directory
    }

    public static func createWithBranch(
        in repository: URL,
        name: String,
        executor: any GitCommandExecuting,
        authorizeLaunch: (@Sendable () throws -> Void)? = nil,
        authorizeAsyncLaunch: (@Sendable () async throws -> Void)? = nil,
        startPoint: String? = nil,
    ) async throws
        -> (directory: URL, branch: String) {
        try await create(
            exactPlan: plan(in: repository, name: name),
            executor: executor,
            authorizeLaunch: authorizeLaunch, authorizeAsyncLaunch: authorizeAsyncLaunch, startPoint: startPoint,
        )
    }

    /// Read-only location selection. It does not launch Git, create a folder or reserve a branch.
    public static func plan(in repository: URL, name: String) throws -> Plan {
        let repository = repository.standardizedFileURL
        let slug = slug(name)
        let parent = repository.deletingLastPathComponent()
        var target = parent.appendingPathComponent("\(repository.lastPathComponent)-\(slug)")
        var suffix = 2
        while pathIsOccupied(target) {
            target = parent.appendingPathComponent("\(repository.lastPathComponent)-\(slug)-\(suffix)")
            suffix += 1
        }
        let branch = "cockpit/\(target.lastPathComponent.dropFirst(repository.lastPathComponent.count + 1))"
        return try Plan(repository: repository, directory: target, branch: branch)
    }

    /// Materializes only this saved plan. A collision never selects another name or retries.
    public static func create(
        exactPlan: Plan, executor: any GitCommandExecuting,
        authorizeLaunch: (@Sendable () throws -> Void)? = nil,
        authorizeAsyncLaunch: (@Sendable () async throws -> Void)? = nil,
        startPoint: String? = nil,
    ) async throws -> (directory: URL, branch: String) {
        // A commit ID (`GitMainCheckoutBase.startPoint`) or HEAD; a commit sets up no upstream tracking.
        let startPoint = startPoint.flatMap { GitWorkspaceParsing.objectID($0) ? $0 : nil } ?? "HEAD"
        guard !pathIsOccupied(exactPlan.directory) else {
            throw GitWorktreeError.pathCollision(exactPlan.directory.path)
        }
        try await requireUnusedBranch(
            exactPlan, executor: executor, authorizeLaunch: authorizeLaunch, authorizeAsyncLaunch: authorizeAsyncLaunch,
        )
        // Planning and the read-only branch query may race with another creator.
        guard !pathIsOccupied(exactPlan.directory) else {
            throw GitWorktreeError.pathCollision(exactPlan.directory.path)
        }
        // Native `-b` rejects a concurrently created branch; never force/reset an existing ref.
        try await run(
            in: exactPlan.repository,
            arguments: ["worktree", "add", "-b", exactPlan.branch, exactPlan.directory.path, startPoint],
            timeout: checkoutTimeout, executor: executor,
            authorizeLaunch: authorizeLaunch, authorizeAsyncLaunch: authorizeAsyncLaunch,
        )
        return (exactPlan.directory, exactPlan.branch)
    }

    public enum Removal: Equatable, Sendable {
        case removed
        case kept(String)
    }

    /// Removes a Cockpit worktree and its branch only while verifiably untouched: on its own branch,
    /// no tracked or untracked change, no commit that another local branch lacks. Never forces;
    /// native `worktree remove` and `branch -d` keep their own refusals.
    public static func removeIfUntouched(
        directory: URL, branch: String, repository: URL, executor: any GitCommandExecuting,
    ) async -> Removal {
        guard branch.hasPrefix("cockpit/") else { return .kept("kein Cockpit-Branch") }
        guard directory.standardizedFileURL != repository.standardizedFileURL else {
            return .kept("Hauptcheckout wird nie entfernt")
        }
        do {
            if let reason = try await useReason(
                directory: directory, branch: branch, repository: repository, executor,
            ) {
                return .kept(reason)
            }
            try await run(
                in: repository, arguments: ["worktree", "remove", directory.path], timeout: checkoutTimeout,
                executor: executor, authorizeLaunch: nil, authorizeAsyncLaunch: nil,
            )
            // Native `branch -d` judges against the upstream, else the main checkout's HEAD; one lagging
            // behind origin kept the branch of a worker that pushed there itself (TC#352). Never `-D`.
            let prior = await trackOriginDefault(branch, repository: repository, executor: executor)
            do {
                try await run(
                    in: repository, arguments: ["branch", "-d", branch], executor: executor,
                    authorizeLaunch: nil, authorizeAsyncLaunch: nil,
                )
            } catch {
                // The branch stays, so its tracking does too (TC#382).
                if let prior {
                    await restoreUpstream(prior, of: branch, repository: repository, executor: executor)
                }
                return .kept("Ordner samt Build-Ausgaben entfernt, nur der Branch bleibt (branch -d verweigert)")
            }
            return .removed
        } catch {
            return .kept(error.localizedDescription)
        }
    }

    /// Another HEAD, a tracked or untracked change, a commit no other branch (local or origin's) has, or a stash entry
    /// made on this branch (the stash is shared by every worktree) keeps the worktree.
    private static func useReason(
        directory: URL, branch: String, repository: URL, _ executor: any GitCommandExecuting,
    ) async throws -> String? {
        // `symbolic-ref -q` exits 1 without output on a detached HEAD: a use to name, not a failure (TC#383).
        let head = try await output(
            in: directory,
            ["symbolic-ref", "-q", "HEAD"],
            executor: executor,
            accepting: [0, 1],
        )
        let status = try await output(
            in: directory, ["status", "--porcelain", "--untracked-files=all"], executor: executor,
        )
        let unique = try await output(in: repository, [
            "rev-list", "--count", "refs/heads/" + branch, "--not", "--exclude=" + branch, "--branches",
            "--remotes=origin",
        ], executor: executor)
        guard head == "refs/heads/" + branch, status.isEmpty, unique == "0" else {
            return usedReason(head: head, branch: branch, status: status, unique: unique)
        }
        let stashes = try await output(in: repository, ["stash", "list", "--format=%gs"], executor: executor)
        let marker = "on \(branch.lowercased()):"
        if stashes.lowercased().split(separator: "\n").contains(where: { $0.contains(marker) }) {
            return "Stash-Eintrag auf \(branch) vorhanden"
        }
        // In the default branch, and with a project remote also pushed there.
        let tip = try await output(in: repository, ["rev-parse", "refs/heads/" + branch], executor: executor)
        return await GitIntegration.gap(revision: tip, repository: repository, executor: executor)
    }

    private static func output(
        in directory: URL, _ arguments: [String], executor: any GitCommandExecuting, accepting: Set<Int32> = [0],
    ) async throws -> String {
        let result = try await executor.execute(GitCommandRequest(directory: directory, arguments: arguments))
        guard accepting.contains(result.status), !result.stdoutTruncated, !result.stderrTruncated else {
            throw GitWorktreeError.gitFailed(String(bytes: result.stderr, encoding: .utf8) ?? "git \(arguments[0])")
        }
        return String(bytes: result.stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func pathIsOccupied(_ directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.path)
            || (try? FileManager.default.destinationOfSymbolicLink(atPath: directory.path)) != nil
    }

    private static func requireUnusedBranch(
        _ plan: Plan, executor: any GitCommandExecuting, authorizeLaunch: (@Sendable () throws -> Void)?,
        authorizeAsyncLaunch: (@Sendable () async throws -> Void)?,
    ) async throws {
        let result = try await executor.execute(GitCommandRequest(
            directory: plan.repository, arguments: ["show-ref", "--verify", "--quiet", "refs/heads/" + plan.branch],
            timeout: 30, changesRepository: false, authorizeLaunch: authorizeLaunch,
            authorizeAsyncLaunch: authorizeAsyncLaunch,
        ))
        guard !result.stdoutTruncated, !result.stderrTruncated else { throw GitExecutionError.incompleteOutput }
        switch result.status {
        case 0: throw GitWorktreeError.branchCollision(plan.branch)
        case 1: return
        default:
            throw GitWorktreeError.gitFailed(
                String(bytes: result.stderr + result.stdout, encoding: .utf8) ?? "Git-Ausgabe nicht lesbar",
            )
        }
    }

    /// "Tests für Login" → "tests-fur-login": lowercase ASCII letters, digits and dashes.
    static func slug(_ name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        let parts = folded.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        let joined = parts.joined(separator: "-")
        return joined.isEmpty ? "session" : String(joined.prefix(40))
    }

    private static func run(
        in repository: URL, arguments: [String], timeout: TimeInterval = 30, executor: any GitCommandExecuting,
        authorizeLaunch: (@Sendable () throws -> Void)?,
        authorizeAsyncLaunch: (@Sendable () async throws -> Void)?,
    ) async throws {
        let result = try await executor.execute(GitCommandRequest(
            directory: repository, arguments: arguments, timeout: timeout, changesRepository: true,
            authorizeLaunch: authorizeLaunch, authorizeAsyncLaunch: authorizeAsyncLaunch,
        ))
        guard !result.stdoutTruncated, !result.stderrTruncated else {
            throw GitExecutionError.interrupted(mayHaveChangedRepository: true)
        }
        guard result.status == 0 else {
            throw GitWorktreeError.gitFailed(
                String(bytes: result.stderr + result.stdout, encoding: .utf8) ?? "Git-Ausgabe nicht lesbar",
            )
        }
    }
}
