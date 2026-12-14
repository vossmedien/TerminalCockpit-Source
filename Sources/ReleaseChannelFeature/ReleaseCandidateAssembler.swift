import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Merges the queued branches into one fresh candidate branch in its own worktree and freezes the
/// result. Git runs only through the injected `GitCommandExecuting` port (ADR 0030). A conflict, a
/// moved branch or any Git failure aborts the merge, removes the candidate worktree and branch this
/// run created, and rejects the candidate with the reason; its entries stay queued.
public struct ReleaseCandidateAssembler: Sendable {
    public let store: ReleaseChannelStore
    public let executor: any GitCommandExecuting
    /// Candidate worktrees live outside the project: `<parent>/<project key>/<label>/<project folder>`,
    /// keeping the project's folder name (XcodeGen writes it into generated projects).
    public let worktreeParent: URL
    public let now: @Sendable () -> Date
    /// Return path for remote workers' branches; unwired it prepares nothing (`NoRemoteTipPreparation`).
    public let remoteTips: any ReleaseRemoteTipPreparing

    /// Where candidate worktrees live unless a caller (every test) names its own throwaway folder.
    public static let standardWorktreeParent = URL(
        fileURLWithPath: "/private/tmp/terminal-cockpit-release", isDirectory: true,
    )

    public init(
        store: ReleaseChannelStore, executor: any GitCommandExecuting,
        worktreeParent: URL = ReleaseCandidateAssembler.standardWorktreeParent,
        now: @escaping @Sendable () -> Date = { Date() },
        remoteTips: any ReleaseRemoteTipPreparing = NoRemoteTipPreparation(),
    ) {
        self.store = store
        self.executor = executor
        self.worktreeParent = worktreeParent
        self.now = now
        self.remoteTips = remoteTips
    }

    /// Resolves the branch tip and checks it equals `commit` and is not yet contained in the base. The return
    /// path runs first; a remote mirror counts only when its tip is exactly the requested full commit.
    public func verifiedTip(branch: String, commit: String) async throws -> String {
        guard ReleaseChannel.isSafeBranch(branch) else { throw ReleaseChannelError.invalid("branch") }
        let hint = Self.isCommitSpec(commit) ? await remoteTips.prepareTip(branch: branch, commit: commit) : nil
        let tip = try await resolveTip(branch: branch, commit: commit, hint: hint)
        let configuration = try await resolvedConfiguration()
        let base = try await revision(configuration.base + "^{commit}", in: store.projectRoot)
        let contained = try await git(["merge-base", "--is-ancestor", tip, base], in: store.projectRoot)
        guard contained.status != 0 else {
            throw ReleaseChannelError.git("\(branch) ist bereits in \(configuration.base) enthalten")
        }
        try await verifyProjectFile(tip: tip, base: base)
        return tip
    }

    public func assemble(holder: String, label: String?, entryIDs: [String]?, installedBuild: Int? = nil)
        async throws -> ReleaseCandidate {
        let configuration = try await resolvedConfiguration()
        let baseCommit = try await revision(configuration.base + "^{commit}", in: store.projectRoot)
        let (candidate, entries) = try store.mutate { state in
            try ReleaseChannel.beginCandidate(
                &state, holder: holder, label: label, entryIDs: entryIDs, configuration: configuration,
                baseCommit: baseCommit, installedBuild: installedBuild, now: now(),
            )
        }
        let worktree = worktreeURL(label: candidate.label)
        var created = false
        do {
            try await createWorktree(worktree, candidate: candidate)
            created = true
            let merges = try await merge(entries, into: worktree, candidate: candidate)
            return try await freeze(candidate, entries: entries, merges: merges, worktree: worktree, holder: holder)
        } catch let failure as AssemblyFailure {
            if created {
                await removeCandidate(worktree, branch: candidate.branch)
            }
            try reject(candidate, reason: failure.reason, culprit: failure.culprit, actor: holder)
            throw ReleaseChannelError.git(failure.reason)
        } catch {
            if created {
                await removeCandidate(worktree, branch: candidate.branch)
            }
            try reject(candidate, reason: error.localizedDescription, culprit: nil, actor: holder)
            throw error
        }
    }

    /// Removes a candidate worktree that holds no uncommitted change; the branch stays for delivery.
    public func removeWorktree(_ path: String) async {
        _ = try? await git(["worktree", "remove", path], in: store.projectRoot, changes: true)
    }

    /// Drops a rejected candidate's worktree, including build leftovers, and its branch.
    public func discard(_ candidate: ReleaseCandidate) async {
        guard let path = candidate.worktreePath else { return }
        await removeCandidate(URL(fileURLWithPath: path, isDirectory: true), branch: candidate.branch)
    }

    func worktreeURL(label: String) -> URL {
        // FNV-1a keeps the key stable across processes, unlike `hashValue`.
        let common = store.directory.deletingLastPathComponent().path
        let hash = common.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        let key = store.projectRoot.lastPathComponent + "-" + String(hash, radix: 16)
        return worktreeParent.appendingPathComponent(key, isDirectory: true)
            .appendingPathComponent(label, isDirectory: true)
            .appendingPathComponent(store.projectRoot.lastPathComponent, isDirectory: true)
    }

    private func createWorktree(_ worktree: URL, candidate: ReleaseCandidate) async throws {
        guard !FileManager.default.fileExists(atPath: worktree.path) else {
            throw AssemblyFailure(reason: "Kandidatenordner existiert bereits: \(worktree.path)")
        }
        try FileManager.default.createDirectory(
            at: worktree.deletingLastPathComponent(), withIntermediateDirectories: true,
        )
        let result = try await git(
            ["worktree", "add", "-b", candidate.branch, worktree.path, candidate.baseCommit],
            in: store.projectRoot, changes: true,
        )
        guard result.status == 0 else {
            throw AssemblyFailure(reason: "Kandidaten-Worktree nicht anlegbar: \(Self.text(result.stderr))")
        }
    }

    private func merge(_ entries: [ReleaseQueueEntry], into worktree: URL, candidate: ReleaseCandidate)
        async throws -> [String: String] {
        var merges: [String: String] = [:]
        for entry in entries {
            if let reason = try await queuedTipFailure(entry) {
                throw AssemblyFailure(reason: reason, culprit: entry.id)
            }
            let message = "release: \(entry.branch) (\(entry.commit.prefix(8))) in Kandidat \(candidate.label)"
            let result = try await git(
                ["merge", "--no-ff", "--no-edit", "-m", message, entry.commit], in: worktree, changes: true,
            )
            guard result.status == 0 else {
                throw try await conflict(entry, in: worktree, detail: Self.text(result.stdout + result.stderr))
            }
            merges[entry.id] = try await revision("HEAD", in: worktree)
        }
        return merges
    }

    private func conflict(_ entry: ReleaseQueueEntry, in worktree: URL, detail: String) async throws
        -> AssemblyFailure {
        let files = try await git(["diff", "--name-only", "--diff-filter=U"], in: worktree)
        _ = try await git(["merge", "--abort"], in: worktree, changes: true)
        let names = Self.text(files.stdout).split(whereSeparator: \.isNewline).prefix(20).joined(separator: ", ")
        let reason = names.isEmpty
            ? "Merge von \(entry.branch) fehlgeschlagen: \(detail.prefix(300))"
            : "Mergekonflikt mit \(entry.branch) in \(names)"
        return AssemblyFailure(reason: reason, culprit: entry.id)
    }

    private func freeze(
        _ candidate: ReleaseCandidate, entries: [ReleaseQueueEntry], merges: [String: String], worktree: URL,
        holder: String,
    ) async throws -> ReleaseCandidate {
        let head = try await revision("HEAD", in: worktree)
        let tree = try await revision("HEAD^{tree}", in: worktree)
        let others = try store.read().queue.filter { $0.status == .queued }
        let document = ReleaseFreeze(
            candidate: candidate, holder: holder, head: head, tree: tree, entries: entries, merges: merges,
            notIncluded: others, frozenAt: now(),
        )
        let folder = store.candidatesDirectory.appendingPathComponent(candidate.label, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("freeze.json")
        try document.encoded().write(to: path, options: .atomic)
        return try store.mutate { state in
            try ReleaseChannel.markFrozen(
                &state, candidateID: candidate.id, worktree: worktree.path, head: head, tree: tree,
                freezePath: path.path, now: now(),
            )
        }
    }

    private func reject(_ candidate: ReleaseCandidate, reason: String, culprit: String?, actor: String) throws {
        try store.mutate { state in
            try ReleaseChannel.reject(
                &state, candidateID: candidate.id, reason: reason, culprit: culprit, actor: actor, now: now(),
            )
        }
    }

    /// Only the worktree and branch this run created are removed; `--force` covers a merge Git could not
    /// abort, `-D` the merge commits that exist nowhere else and are reproducible from the queue.
    private func removeCandidate(_ worktree: URL, branch: String) async {
        _ = try? await git(["worktree", "remove", "--force", worktree.path], in: store.projectRoot, changes: true)
        _ = try? await git(["branch", "-D", branch], in: store.projectRoot, changes: true)
    }

    func revision(_ spec: String, in directory: URL) async throws -> String {
        let result = try await git(["rev-parse", "--verify", "--quiet", "--end-of-options", spec], in: directory)
        let value = Self.text(result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0, !value.isEmpty else { throw ReleaseChannelError.git("\(spec) nicht auflösbar") }
        return value
    }

    func git(_ arguments: [String], in directory: URL, changes: Bool = false) async throws
        -> GitCommandResult {
        try await executor.execute(GitCommandRequest(
            directory: directory, arguments: arguments, timeout: changes ? 180 : 30, changesRepository: changes,
        ))
    }

    static func text(_ data: Data) -> String {
        String(bytes: data, encoding: .utf8) ?? ""
    }
}

struct AssemblyFailure: Error {
    let reason: String
    var culprit: String?
}
