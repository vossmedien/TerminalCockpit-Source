import Foundation
import ReleaseChannelFeature

struct ReleaseGateRunner {
    let store: ReleaseChannelStore
    let entry: ReleaseQueueEntry
    let configuration: ReleaseChannelConfiguration
    let command: String
    let runners: [String]
    let worktreeParent: URL
    let timeLimit: TimeInterval
    private static let overlayPaths = ["Scripts", ".swiftformat", ".swiftlint.yml"]

    func execute() throws -> Int32 {
        let gatesDirectory = store.directory.appendingPathComponent("gates", isDirectory: true)
        try FileManager.default.createDirectory(at: gatesDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreeParent, withIntermediateDirectories: true)
        let startedAt = Date()
        let logURL = gatesDirectory.appendingPathComponent("\(entry.id)-\(Int(startedAt.timeIntervalSince1970)).log")
        Self.recordAttempt(
            store: store, entry: entry, outcome: .running, exitStatus: nil,
            reason: "Gate läuft", startedAt: startedAt, logURL: logURL, incrementRetry: false,
        )
        let worktree = worktreeParent.appendingPathComponent("gate-" + UUID().uuidString, isDirectory: true)
        guard git(store.projectRoot, ["worktree", "add", "--detach", worktree.path, entry.commit]) != nil else {
            throw ReleaseChannelError.git("Gate-Worktree für \(entry.commit.prefix(12)) nicht anlegbar")
        }
        defer { _ = git(store.projectRoot, ["worktree", "remove", "--force", worktree.path]) }
        let runnerRoot = worktreeParent.appendingPathComponent("trusted-" + UUID().uuidString, isDirectory: true)
        try prepareTrustedRunner(from: worktree, into: runnerRoot)
        defer { removeDirectory(runnerRoot) }

        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        return try runAgainstRunner(
            worktree: worktree,
            runnerRoot: runnerRoot,
            log: log,
            logURL: logURL,
            startedAt: startedAt,
        )
    }

    private func runAgainstRunner(
        worktree: URL, runnerRoot: URL, log: FileHandle, logURL: URL, startedAt: Date,
    ) throws -> Int32 {
        if let problem = ReleaseGateCommand.scriptProblem(command, in: runnerRoot) {
            let line = "\(ReleaseGateCommand.failedPrefix) \(problem) auf Release-Basis; Gate-Skript dort prüfen\n"
            log.write(Data(line.utf8))
            _ = record(status: 1, worktree: worktree, runnerRoot: runnerRoot, log: logURL, startedAt: startedAt)
            return 1
        }
        var outcome = Outcome.infrastructure(ReleaseGateCommand.hostUnsuitable)
        for runner in runners {
            outcome = try attempt(runner, directory: runnerRoot, log: log, deadline: startedAt + timeLimit)
            guard case .infrastructure = outcome else { break }
            log.write(Data("release-gate: Host oder Werkzeug ungeeignet, nächster Host\n".utf8))
        }
        return finish(
            outcome,
            worktree: worktree,
            runnerRoot: runnerRoot,
            logURL: logURL,
            startedAt: startedAt,
            log: log,
        )
    }

    private func finish(
        _ outcome: Outcome, worktree: URL, runnerRoot: URL, logURL: URL, startedAt: Date, log: FileHandle,
    ) -> Int32 {
        switch outcome {
        case let .finished(status):
            let passed = record(
                status: status, worktree: worktree, runnerRoot: runnerRoot, log: logURL, startedAt: startedAt,
            )
            return passed ? 0 : (status == 0 ? 1 : status)
        case let .infrastructure(exitCode):
            Self.recordAttempt(
                store: store, entry: entry, outcome: .infrastructure, exitStatus: exitCode,
                reason: "Host oder Werkzeug ungeeignet (Exit \(exitCode))", startedAt: startedAt, logURL: logURL,
            )
            return ReleaseGateCommand.hostUnsuitable
        case .timedOut:
            log.write(Data("release-gate: Zeitlimit von \(Int(timeLimit / 60)) Minuten, kein Beleg\n".utf8))
            Self.recordAttempt(
                store: store, entry: entry, outcome: .infrastructure, exitStatus: 124,
                reason: "Zeitlimit von \(Int(timeLimit / 60)) Minuten überschritten",
                startedAt: startedAt, logURL: logURL,
            )
            return ReleaseGateCommand.hostUnsuitable
        case .superseded:
            Self.recordAttempt(
                store: store, entry: entry, outcome: .aborted, exitStatus: nil,
                reason: "Eintrag während des Laufs ersetzt oder aus der Schlange entfernt",
                startedAt: startedAt, logURL: logURL,
            )
            return ReleaseGateCommand.hostUnsuitable
        }
    }

    private func prepareTrustedRunner(from worktree: URL, into runnerRoot: URL) throws {
        let baseRef = resolveBaseRef()
        guard let baseCommit = git(store.projectRoot, ["rev-parse", "--verify", "\(baseRef)^{commit}"]) else {
            throw ReleaseChannelError.git("Vertrauenswürdige Release-Basis \(baseRef) fehlt")
        }
        let cp = runTool("/bin/cp", ["-cR", worktree.path, runnerRoot.path])
        if cp != 0, runTool("/usr/bin/ditto", [worktree.path, runnerRoot.path]) != 0 {
            throw ReleaseChannelError.git("Gate-Ausführungsordner nicht kopierbar")
        }
        let candidateBaselines = readBaselines(in: worktree.appendingPathComponent("Scripts", isDirectory: true))
        let fm = FileManager.default
        for item in Self.overlayPaths + [".build/tools"] {
            let target = runnerRoot.appendingPathComponent(item)
            makeWritable(target)
            try? fm.removeItem(at: target)
        }
        try extractTrustedOverlay(
            baseRef: baseRef,
            baseCommit: baseCommit,
            into: runnerRoot,
            baselines: candidateBaselines,
        )
    }

    private func extractTrustedOverlay(
        baseRef: String, baseCommit: String, into runnerRoot: URL, baselines: [String: Data],
    ) throws {
        let fm = FileManager.default
        let present = (git(store.projectRoot, ["ls-tree", "--name-only", baseCommit, "--"] + Self.overlayPaths) ?? "")
            .split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
        guard !present.isEmpty else { return }
        let tarFile = runnerRoot.appendingPathComponent(".trusted-overlay-\(UUID().uuidString).tar")
        defer { try? fm.removeItem(at: tarFile) }
        guard git(
            store.projectRoot,
            ["archive", "--format=tar", "--output=\(tarFile.path)", baseCommit, "--"] + present,
        ) != nil, runTool("/usr/bin/tar", ["-xf", tarFile.path, "-C", runnerRoot.path]) == 0 else {
            throw ReleaseChannelError.git("Vertrauenswürdiges Gate-Harness von \(baseRef) nicht extrahierbar")
        }
        let runnerScripts = runnerRoot.appendingPathComponent("Scripts", isDirectory: true)
        for (name, candData) in baselines {
            let target = runnerScripts.appendingPathComponent(name)
            guard fm.fileExists(atPath: target.path),
                  let baseStr = try? String(contentsOf: target, encoding: .utf8),
                  let candStr = String(data: candData, encoding: .utf8) else { continue }
            let reconciled = ReleaseGateCommand.reconcileBaseline(base: baseStr, candidate: candStr)
            try? reconciled.write(to: target, atomically: true, encoding: .utf8)
        }
        for item in present {
            let path = runnerRoot.appendingPathComponent(item).path
            _ = runTool("/bin/chmod", ["-R", "a-w", path])
            _ = runTool("/usr/bin/find", [path, "-type", "d", "-exec", "/bin/chmod", "755", "{}", "+"])
        }
    }
}

extension ReleaseGateRunner {
    enum Outcome {
        case finished(Int32), infrastructure(Int32), superseded, timedOut
    }

    static func recordAttempt(
        store: ReleaseChannelStore, entry: ReleaseQueueEntry, outcome: ReleaseGateAttempt.Outcome,
        exitStatus: Int32?, reason: String, startedAt: Date, logURL: URL?, incrementRetry: Bool = true,
    ) {
        let now = Date()
        _ = try? store.mutate { state in
            let previous = state.queue.first { $0.id == entry.id && $0.commit == entry.commit }?.lastGateAttempt
            let count = (previous?.retryCount ?? 0) + (incrementRetry && outcome == .infrastructure ? 1 : 0)
            let nextRetry = outcome == .infrastructure && count < ReleaseGateAttempt.maximumRetries
                ? now.addingTimeInterval(ReleaseGateAttempt.retryDelay * Double(count)) : nil
            let attempt = ReleaseGateAttempt(
                commit: entry.commit, outcome: outcome, exitStatus: exitStatus, reason: reason,
                startedAt: startedAt, updatedAt: now, retryCount: count, nextRetryAt: nextRetry, logPath: logURL?.path,
            )
            try ReleaseChannel.recordGateAttempt(&state, entryID: entry.id, attempt: attempt, now: now)
        }
    }

    private func resolveBaseRef() -> String {
        if configuration.baseIsExplicit {
            return configuration.base
        }
        if let head = git(store.projectRoot, ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"]),
           let ref = ReleaseBaseBranch.remoteRef(symbolicRef: head),
           git(store.projectRoot, ["rev-parse", "--verify", "\(ref)^{commit}"]) != nil {
            return ref
        }
        for ref in ReleaseBaseBranch.fallbacks
            where git(store.projectRoot, ["rev-parse", "--verify", "\(ref)^{commit}"]) != nil {
            return ref
        }
        return configuration.base
    }

    private func readBaselines(in scriptsDir: URL) -> [String: Data] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: scriptsDir.path) else { return [:] }
        return Dictionary(uniqueKeysWithValues: names.filter { $0.hasSuffix(".baseline") }.compactMap { name in
            (try? Data(contentsOf: scriptsDir.appendingPathComponent(name))).map { (name, $0) }
        })
    }

    private func record(status: Int32, worktree: URL, runnerRoot: URL, log: URL, startedAt: Date) -> Bool {
        var lines: [String] = []
        let head = git(worktree, ["rev-parse", "HEAD"])
        let runnerHead = git(runnerRoot, ["rev-parse", "HEAD"])
        let cleanWorktree = git(worktree, ["status", "--porcelain", "--untracked-files=all"]) == ""
        let cleanRunner = git(runnerRoot, [
            "status", "--porcelain", "--untracked-files=all", "--",
            ":(exclude)Scripts", ":(exclude).swiftformat", ":(exclude).swiftlint.yml", ":(exclude).build/tools",
        ]) == ""
        var passed = status == 0
        if head != entry.commit || runnerHead != entry.commit || !cleanWorktree || !cleanRunner {
            passed = false
            lines = ["Gate veränderte HEAD oder Arbeitsbaum; der Lauf belegt \(entry.commit.prefix(12)) nicht"]
        } else if !passed {
            lines = ReleaseGateCommand.failingLines((try? String(contentsOf: log, encoding: .utf8)) ?? "")
        }
        let receipt = ReleaseGateReceipt(
            commit: entry.commit, result: passed ? .passed : .failed, command: command, startedAt: startedAt,
            finishedAt: Date(), failingLines: passed ? [] : lines, logPath: log.path,
        )
        _ = try? store.mutate { try ReleaseChannel.recordGate(&$0, entryID: entry.id, receipt: receipt, now: Date()) }
        return passed
    }

    private func attempt(_ runner: String, directory: URL, log: FileHandle, deadline: Date) throws -> Outcome {
        let line = runner.isEmpty ? command
            : runner + " " + ReleaseGateCommand.quoted(ReleaseGateCommand.hostGuard + command)
        log.write(Data("release-gate: \(entry.branch) @ \(entry.commit): \(line)\n".utf8))
        let pid = try ReleaseBuildProcess.spawn(
            command: line, directory: directory.path, log: log.fileDescriptor,
            environment: ProcessInfo.processInfo.environment,
        )
        var stop: Outcome?
        let status = ReleaseBuildProcess.wait(pid) {
            if Date() >= deadline {
                stop = .timedOut
            } else if !stillQueued() {
                stop = .superseded
            }
            return stop != nil
        }
        if let stop {
            return stop
        }
        return ReleaseGateCommand.infrastructureStatuses.contains(status) ? .infrastructure(status) : .finished(status)
    }

    private func stillQueued() -> Bool {
        guard let state = try? store.read() else { return true }
        return state.queue.contains { $0.id == entry.id && $0.commit == entry.commit && $0.status == .queued }
    }

    private func git(_ directory: URL, _ arguments: [String]) -> String? {
        ReleaseGateCommand.git(directory, arguments)
    }

    private func runTool(_ executable: String, _ arguments: [String]) -> Int32 {
        ReleaseGateCommand.runTool(executable, arguments)
    }

    private func makeWritable(_ url: URL) {
        _ = runTool("/bin/chmod", ["-R", "u+w", url.path])
    }

    private func removeDirectory(_ url: URL) {
        makeWritable(url)
        try? FileManager.default.removeItem(at: url)
    }
}
