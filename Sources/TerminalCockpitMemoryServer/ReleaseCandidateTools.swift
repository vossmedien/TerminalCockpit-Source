import Darwin
import Foundation
import GitWorkspaceAdapter
import ProjectFeature
import ReleaseChannelFeature

/// `cockpit_release_candidate`: assemble, build, reject and complete, all bound to the lease holder.
extension DelegationMCPServer {
    /// Candidate worktrees go to this server's own parent when it has one (tests name a throwaway
    /// folder); production keeps the shared release folder.
    func releaseAssembler(store: ReleaseChannelStore) -> ReleaseCandidateAssembler {
        ReleaseCandidateAssembler(
            store: store, executor: GitProcessExecutor(),
            worktreeParent: releaseWorktreeParent ?? ReleaseCandidateAssembler.standardWorktreeParent,
        )
    }

    func releaseCandidate(_ arguments: [String: Any], store: ReleaseChannelStore, actor: String) throws
        -> [String: Any] {
        let action = try requiredMessageText(arguments, "action")
        let assembler = releaseAssembler(store: store)
        switch action {
        case "assemble":
            let label = (arguments["label"] as? String)?.trimmed
            let ids = (arguments["entry_ids"] as? [Any])?.compactMap { $0 as? String }
            // An explicit label only needs the installed build for the "newer" check, so it may go without.
            let installed = label == nil
                ? try Self.installedBuild(projectRoot: store.projectRoot)
                : try? Self.installedBuild(projectRoot: store.projectRoot)
            let candidate = try ReleaseAsync.wait {
                try await assembler.assemble(holder: actor, label: label, entryIDs: ids, installedBuild: installed)
            }
            return try releaseReply(
                store, actor: actor,
                note: "Kandidat \(candidate.label) eingefroren: \(candidate.branch) @ \(candidate.contentHead ?? ""), "
                    + "Freeze \(candidate.freezePath ?? ""). Nächster Schritt: action build.",
            )
        case "build":
            return try releaseBuild(arguments, store: store, actor: actor)
        case "reject", "complete":
            return try releaseClose(action, arguments: arguments, store: store, actor: actor, assembler: assembler)
        default:
            throw DelegationToolError.invalid("action")
        }
    }

    /// reject returns the entries with a reason, stops a running build's own process group and drops the
    /// candidate worktree and branch; complete records delivery and drops the clean worktree only.
    private func releaseClose(
        _ action: String, arguments: [String: Any], store: ReleaseChannelStore, actor: String,
        assembler: ReleaseCandidateAssembler,
    ) throws -> [String: Any] {
        let (candidate, _) = try openCandidate(arguments, store: store, actor: actor)
        let reason = action == "reject" ? try requiredMessageText(arguments, "reason") : ""
        let revision = (arguments["revision"] as? String)?.trimmed
        // Ownership and the phase used for cleanup are read under the same lock as the change.
        let previous = try store.mutate { state in
            let previous = state.candidate
            if action == "reject" {
                try ReleaseChannel.rejectAsHolder(
                    &state, holder: actor, candidateID: candidate.id, reason: reason, now: Date(),
                )
            } else {
                try ReleaseChannel.complete(
                    &state, holder: actor, candidateID: candidate.id, revision: revision, now: Date(),
                )
            }
            return previous
        }
        if action == "reject" {
            if let previous, previous.phase == .building, previous.build?.finishedAt == nil {
                stopBuild(of: previous, store: store, actor: actor)
            }
            ReleaseAsync.waitQuietly { await assembler.discard(candidate) }
        } else if let path = candidate.worktreePath {
            ReleaseAsync.waitQuietly { await assembler.removeWorktree(path) }
        }
        let outcome = action == "reject" ? "zurückgewiesen" : "als geliefert vermerkt"
        return try releaseReply(store, actor: actor, note: "Kandidat \(candidate.label) \(outcome).")
    }

    /// Ends every process of the rejected candidate's build, detached workers included (TERM, KILL
    /// after the grace period), and records the end in the channel history.
    private func stopBuild(of candidate: ReleaseCandidate, store: ReleaseChannelStore, actor: String) {
        let outcome = ReleaseBuildTermination.stop(build: candidate.build, worktreePath: candidate.worktreePath)
        let detail = ReleaseBuildTermination.summary(outcome, label: candidate.label)
        _ = try? store.mutate {
            ReleaseChannel.recordBuildStop(&$0, candidateID: candidate.id, detail: detail, actor: actor, now: Date())
        }
    }

    /// The current candidate, optionally pinned by `candidate_id`; reject/complete need the lease.
    private func openCandidate(_ arguments: [String: Any], store: ReleaseChannelStore, actor: String) throws
        -> (ReleaseCandidate, ReleaseLease) {
        let state = try store.read()
        guard let lease = state.activeLease(at: Date()), lease.holder == actor else {
            throw ReleaseChannelError.leaseMissing
        }
        guard let candidate = state.candidate,
              (arguments["candidate_id"] as? String).map({ $0 == candidate.id }) ?? true
        else { throw ReleaseChannelError.candidateMissing }
        return (candidate, lease)
    }

    /// Starts `release-run` detached (own session, survives this helper) and waits briefly until it
    /// has bound the build to the candidate.
    private func releaseBuild(_ arguments: [String: Any], store: ReleaseChannelStore, actor: String) throws
        -> [String: Any] {
        // Candidate and token come from one read that also proved the caller holds the lease; after a
        // transfer `release-run` refuses this token.
        let (candidate, lease) = try openCandidate(arguments, store: store, actor: actor)
        guard candidate.phase == .frozen else { throw ReleaseChannelError.candidateMissing }
        guard try ReleaseChannelConfiguration.load(projectRoot: store.projectRoot).buildCommand != nil else {
            throw ReleaseChannelError.invalidConfiguration(ReleaseChannelConfiguration.relativePath + " buildCommand")
        }
        guard let helper = executable.path else { throw ReleaseChannelError.leaseMissing }
        try ReleaseRunCommand.spawnDetached(
            helper: helper, repository: store.projectRoot.path, candidateID: candidate.id, token: lease.token,
        )
        for _ in 0 ..< 30 {
            guard try store.read().candidate?.phase == .frozen else { break }
            usleep(100_000)
        }
        return try releaseReply(
            store, actor: actor,
            note: "Build für Kandidat \(candidate.label) gestartet; Status über cockpit_release_status.",
        )
    }
}

extension DelegationMCPServer {
    /// The installed build from the project's optional `installedBuildCommand` (at most 10 s); nil without
    /// one, an error when it prints no build number.
    static func installedBuild(projectRoot: URL) throws -> Int? {
        let configuration = try ReleaseChannelConfiguration.load(projectRoot: projectRoot)
        guard let command = configuration.installedBuildCommand else { return nil }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = projectRoot
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning, Date() < deadline {
            usleep(50000)
        }
        if process.isRunning {
            process.terminate()
        }
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0, let number = Int(String(bytes: data, encoding: .utf8)?.trimmed ?? ""),
              (0 ..< 1_000_000_000).contains(number) else {
            throw ReleaseChannelError.invalidConfiguration(
                ReleaseChannelConfiguration.relativePath + " installedBuildCommand",
            )
        }
        return number
    }
}

extension ReleaseAsync {
    static func waitQuietly(_ operation: @escaping @Sendable () async -> Void) {
        _ = try? wait { await operation() }
    }
}
