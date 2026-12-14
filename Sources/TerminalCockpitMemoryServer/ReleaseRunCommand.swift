import Darwin
import Foundation
import GitWorkspaceAdapter
import ProjectFeature
import ReleaseChannelFeature

/// `TerminalCockpitMemoryServer release-run --repo <dir> --candidate <id>` with the lease token in
/// `TERMINAL_COCKPIT_RELEASE_LEASE`: runs the project's configured build command once in the frozen
/// candidate worktree, renews the lease while it runs and records exit status, log and the built
/// HEAD/tree. Exit status is the build's, or 2 invalid, 75 lease/candidate refused, 126 the worktree no
/// longer holds the clean frozen content (the command is not run).
enum ReleaseRunCommand {
    static let name = "release-run"
    static let tokenKey = "TERMINAL_COCKPIT_RELEASE_LEASE"
    /// Waiting for the host's one build slot keeps the release lease alive, but not forever: a build
    /// queued behind a foreign one must not block every control stop of its project for hours
    /// (review 7, W3). After this limit the run gives up and its lease lapses.
    static let slotWaitLimit: TimeInterval = 30 * 60

    static func run(
        _ arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment,
        slotDirectory: URL? = nil, slotWait: TimeInterval = slotWaitLimit,
    ) -> Int32 {
        guard arguments.count == 4, arguments[0] == "--repo", arguments[2] == "--candidate",
              let token = environment[tokenKey], !token.isEmpty else {
            FileHandle.standardError.write(Data("Aufruf: release-run --repo <dir> --candidate <id>\n".utf8))
            return 2
        }
        do {
            let store = try ReleaseChannelStore.locate(URL(fileURLWithPath: arguments[1], isDirectory: true))
            let configuration = try ReleaseChannelConfiguration.load(projectRoot: store.projectRoot)
            guard let command = configuration.buildCommand else { throw ReleaseChannelError.invalid("buildCommand") }
            // One build slot per host (K1, SPAR-AC-6): a second build waits in arrival order instead of
            // being refused. The candidate stays frozen while it waits; nothing runs without the slot.
            // The wait keeps this run's release lease alive, so a queued build does not expire before
            // it may start.
            // A test passes its own directory and wait; production always uses the one host slot.
            var slot = HostBuildSlot(
                directory: slotDirectory ?? HostBuildSlot.standardDirectory,
                label: "release-run " + arguments[3] + " " + token.prefix(8),
            )
            slot.maximumWait = slotWait
            let startedWaiting = Date()
            try slot.acquire {
                guard mayWaitForSlot(started: startedWaiting) else {
                    throw ReleaseChannelError.invalid("build-slot-wait-timeout")
                }
                renew(store, token: token)
            }
            defer { slot.release() }
            let (candidate, holder) = try bind(store, candidateID: arguments[3], token: token, command: command)
            // The command only runs on the exact frozen, clean content; a build that cannot start still
            // ends the candidate, so it never stays `building`.
            let before = revision(of: candidate)
            let unchanged = before.head == candidate.contentHead && before.tree == candidate.contentTree
            let status = unchanged ? (try? execute(
                command, candidate: candidate, store: store, token: token, environment: environment, slot: slot,
            )) ?? 127 : 126
            return try finish(store: store, candidate: candidate, holder: holder, status: status)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            return 75
        }
    }

    /// Records the build's end and discards a rejected candidate; the exit status is the build's, or
    /// 75 when the record could not be written.
    private static func finish(
        store: ReleaseChannelStore, candidate: ReleaseCandidate, holder: String, status: Int32,
    ) throws -> Int32 {
        // Uncommitted tracked or untracked changes mean the build did not prove the frozen tree.
        let after = revision(of: candidate)
        let (head, tree) = (after.head, after.tree)
        let finished: Void? = try? store.mutate {
            try ReleaseChannel.finishBuild(
                &$0, candidateID: candidate.id, exitStatus: status, head: head, tree: tree, actor: holder,
                now: Date(),
            )
        }
        // A rejected candidate, by its build or by the holder meanwhile, leaves no worktree or branch.
        if try store.read().candidate.map({ $0.id == candidate.id && $0.phase == .rejected }) == true {
            let assembler = ReleaseCandidateAssembler(store: store, executor: GitProcessExecutor())
            ReleaseAsync.waitQuietly { await assembler.discard(candidate) }
        }
        return finished == nil ? 75 : status
    }

    /// The bounded wait for the host slot: a queued build renews its lease only inside this window, so
    /// an explicit user stop of the project is never blocked for good (review 7, W3).
    static func mayWaitForSlot(started: Date, now: Date = Date(), limit: TimeInterval = slotWaitLimit) -> Bool {
        now.timeIntervalSince(started) < limit
    }

    /// Moves the frozen candidate to building under the holder whose token this run carries.
    private static func bind(_ store: ReleaseChannelStore, candidateID: String, token: String, command: String)
        throws -> (ReleaseCandidate, String) {
        try store.mutate { state in
            guard let lease = state.activeLease(at: Date()), lease.token == token else {
                throw ReleaseChannelError.leaseMissing
            }
            guard let label = state.candidate?.label, state.candidate?.id == candidateID else {
                throw ReleaseChannelError.candidateMissing
            }
            let log = store.candidatesDirectory.appendingPathComponent(label).appendingPathComponent("build.log")
            let record = ReleaseBuildRecord(command: command, logPath: log.path, startedAt: Date())
            let candidate = try ReleaseChannel.startBuild(
                &state, holder: lease.holder, candidateID: candidateID, record: record, now: Date(),
            )
            return (candidate, lease.holder)
        }
    }

    private static func execute(
        _ command: String, candidate: ReleaseCandidate, store: ReleaseChannelStore, token: String,
        environment: [String: String], slot: HostBuildSlot,
    ) throws -> Int32 {
        guard let worktree = candidate.worktreePath, let logPath = candidate.build?.logPath else {
            throw ReleaseChannelError.candidateMissing
        }
        FileManager.default.createFile(atPath: logPath, contents: nil)
        let log = try FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
        defer { try? log.close() }
        let pid = try ReleaseBuildProcess.spawn(
            command: command, directory: worktree, log: log.fileDescriptor,
            environment: environment.merging([
                tokenKey: token, "TERMINAL_COCKPIT_RELEASE_LABEL": candidate.label,
                "TERMINAL_COCKPIT_RELEASE_CANDIDATE": candidate.id,
                "TERMINAL_COCKPIT_RELEASE_FREEZE": candidate.freezePath ?? "",
            ]) { $1 },
        )
        // The build leads its own group. Recording it keeps the host slot taken even when this helper
        // is killed with -9, while the build would otherwise run unseen in parallel (review 5, point 10).
        slot.recordChild(pid)
        defer { slot.clearChild() }
        do {
            try store.mutate { ReleaseChannel.attachBuildProcess(&$0, candidateID: candidate.id, processID: pid) }
        } catch {
            // Unrecorded, the build could never be stopped; it ends with this run instead.
            killpg(pid, SIGKILL)
            throw error
        }
        var lastBeat = Date()
        return ReleaseBuildProcess.wait(pid) {
            if Date().timeIntervalSince(lastBeat) >= 60 {
                lastBeat = Date()
                renew(store, token: token)
            }
            return !stillBuilding(store, candidateID: candidate.id)
        }
    }

    /// False once the candidate left `building` (holder's reject) or its lease expired; an expired lease
    /// rejects the candidate here, so nobody keeps building without a release owner.
    private static func stillBuilding(_ store: ReleaseChannelStore, candidateID: String) -> Bool {
        func building(_ state: ReleaseChannelState) -> Bool {
            state.candidate?.id == candidateID && state.candidate?.phase == .building
        }
        guard let state = try? store.read() else { return true }
        guard building(state), state.activeLease(at: Date()) == nil else { return building(state) }
        let rejected = try? store.mutate { (state: inout ReleaseChannelState) throws -> Bool in
            guard building(state), state.activeLease(at: Date()) == nil else { return !building(state) }
            try ReleaseChannel.reject(
                &state, candidateID: candidateID, reason: "Release-Besitz während des Builds abgelaufen",
                actor: "release-run", now: Date(),
            )
            return true
        }
        return rejected != true
    }

    /// Renews the lease only while this run's token still owns it; a transfer ends the renewal.
    private static func renew(_ store: ReleaseChannelStore, token: String) {
        let minutes = (try? ReleaseChannelConfiguration.load(projectRoot: store.projectRoot).leaseMinutes) ?? 30
        _ = try? store.mutate { state in
            guard let lease = state.activeLease(at: Date()), lease.token == token else { return }
            _ = try ReleaseChannel.heartbeat(&state, holder: lease.holder, minutes: minutes, now: Date())
        }
    }

    /// HEAD and tree of the candidate worktree; the tree is nil while the worktree is not clean
    /// (ignored build outputs excepted), so a dirty build never matches the frozen content.
    private static func revision(of candidate: ReleaseCandidate) -> (head: String?, tree: String?) {
        guard let worktree = candidate.worktreePath else { return (nil, nil) }
        let directory = URL(fileURLWithPath: worktree, isDirectory: true)
        func git(_ arguments: [String]) -> String? {
            let result = try? ReleaseAsync.wait {
                try await GitProcessExecutor().execute(.init(directory: directory, arguments: arguments))
            }
            guard let result, result.status == 0 else { return nil }
            return String(bytes: result.stdout, encoding: .utf8)?.trimmed
        }
        let clean = git(["status", "--porcelain", "--untracked-files=all"]) == ""
        return (git(["rev-parse", "HEAD"]), clean ? git(["rev-parse", "HEAD^{tree}"]) : nil)
    }

    /// Own session and `/dev/null` stdio, so the build outlives this helper and its agent session.
    static func spawnDetached(helper: String, repository: String, candidateID: String, token: String) throws {
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        posix_spawnattr_init(&attributes)
        posix_spawn_file_actions_init(&actions)
        defer {
            posix_spawnattr_destroy(&attributes)
            posix_spawn_file_actions_destroy(&actions)
        }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let argv = [helper, name, "--repo", repository, "--candidate", candidateID].map { strdup($0) }
        var environment = ProcessInfo.processInfo.environment
        environment[tokenKey] = token
        let envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, helper, &actions, &attributes, argv + [nil], envp + [nil])
        guard status == 0 else { throw ReleaseChannelError.git("release-run nicht startbar (\(status))") }
        // Reaps the child when it ends while this helper still lives; no zombie entry remains.
        let child = pid
        DispatchQueue.global(qos: .utility).async { waitpid(child, nil, 0) }
    }
}
