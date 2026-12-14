import Darwin
import Foundation
import GitWorkspaceAdapter
import ReleaseChannelFeature

/// `TerminalCockpitMemoryServer release-gate --repo <dir> --entry <id>` (TC#241, TC#251): runs the trusted
/// base's `gateCommand` and `Scripts/` harness against the candidate commit in a detached worktree, storing the
/// result as the entry's gate receipt. HEAD and worktree stay untouched; Exit 75 or crash records a visible
/// `lastGateAttempt` instead of silent `pending`.
enum ReleaseGateCommand {
    static let name = "release-gate"
    static let hostUnsuitable: Int32 = 75
    /// Infrastructure outcomes that store no gate verdict, only a visible retryable attempt.
    static let infrastructureStatuses: Set<Int32> = [73, 75, 76, 77, 124, 126, 127]
    static let failedPrefix = "gate-rot:"
    static let timeLimit: TimeInterval = 45 * 60
    static let standardWorktreeParent = ReleaseCandidateAssembler.standardWorktreeParent
        .appendingPathComponent("gates", isDirectory: true)

    static var standardRunners: [String] {
        let buildRun = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/build-run")
        return ["small", "apple"].map {
            "\(quoted(buildRun.path)) --class \($0) --timeout \(Int(timeLimit)) -- /bin/sh -c"
        }
    }

    static let hostGuard = "command -v zsh >/dev/null 2>&1 || exit 75; "

    static func run(
        _ arguments: [String], runners: [String]? = nil, worktreeParent: URL = standardWorktreeParent,
        timeLimit: TimeInterval = timeLimit,
    ) -> Int32 {
        guard arguments.count == 4, arguments[0] == "--repo", arguments[2] == "--entry", !arguments[3].isEmpty else {
            FileHandle.standardError.write(Data("Aufruf: release-gate --repo <dir> --entry <id>\n".utf8))
            return 2
        }
        var store: ReleaseChannelStore?
        var entry: ReleaseQueueEntry?
        do {
            let located = try ReleaseChannelStore.locate(URL(fileURLWithPath: arguments[1], isDirectory: true))
            store = located
            let configuration = try ReleaseChannelConfiguration.load(projectRoot: located.projectRoot)
            guard configuration.requiresGate, let command = configuration.gateCommand?.trimmed else { return 2 }
            guard let found = try located.read().queue.first(where: { $0.id == arguments[3] && $0.status == .queued })
            else { throw ReleaseChannelError.entryMissing(arguments[3]) }
            entry = found
            let run = ReleaseGateRunner(
                store: located, entry: found, configuration: configuration, command: command,
                runners: runners ?? standardRunners, worktreeParent: worktreeParent, timeLimit: timeLimit,
            )
            return try run.execute()
        } catch {
            if let store, let entry {
                ReleaseGateRunner.recordAttempt(
                    store: store, entry: entry, outcome: .aborted, exitStatus: hostUnsuitable,
                    reason: error.localizedDescription, startedAt: Date(), logURL: nil,
                )
            }
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            return hostUnsuitable
        }
    }

    static func launch(helper: String, store: ReleaseChannelStore, entryID: String) throws {
        let line = [helper, name, "--repo", store.projectRoot.path, "--entry", entryID].map(quoted)
            .joined(separator: " ")
        let gates = store.directory.appendingPathComponent("gates", isDirectory: true)
        try FileManager.default.createDirectory(at: gates, withIntermediateDirectories: true)
        let output = open(gates.appendingPathComponent("launch.log").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard output >= 0 else { throw ReleaseChannelError.git("release-gate nicht startbar") }
        defer { close(output) }
        let pid = try ReleaseBuildProcess.spawn(
            command: "exec " + line, directory: store.projectRoot.path, log: output,
            environment: ProcessInfo.processInfo.environment,
        )
        DispatchQueue.global(qos: .utility).async { waitpid(pid, nil, 0) }
    }

    static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    static func scriptProblem(_ command: String, in worktree: URL) -> String? {
        let shellCharacters = "=$`'\"\\;&|<>*?[](){}"
        guard let word = command.split(whereSeparator: \.isWhitespace).first.map(String.init), word.contains("/"),
              !word.hasPrefix("/"), !word.hasPrefix("~"), !word.contains(where: shellCharacters.contains)
        else { return nil }
        let path = worktree.appendingPathComponent(word).path
        guard FileManager.default.fileExists(atPath: path) else { return "\(word) fehlt" }
        return FileManager.default.isExecutableFile(atPath: path) ? nil : "\(word) ist nicht ausführbar"
    }

    static func failingLines(_ log: String) -> [String] {
        let lines = log.split(whereSeparator: \.isNewline).map { String($0).trimmed }.filter { !$0.isEmpty }
        let marked = lines.filter { $0.hasPrefix(failedPrefix) }
            .map { String($0.dropFirst(failedPrefix.count)).trimmed }
        return marked.isEmpty ? Array(lines.suffix(ReleaseGateReceipt.failingLineLimit)) : marked
    }

    /// Reconciles intentional ratchet baseline shrinks via `ReleaseChannel.reconcileBaseline` (TC#251).
    static func reconcileBaseline(base: String, candidate: String) -> String {
        ReleaseChannel.reconcileBaseline(base: base, candidate: candidate)
    }

    static func git(_ directory: URL, _ arguments: [String]) -> String? {
        final class DataBox: @unchecked Sendable { var data = Data() }
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        let box = DataBox()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            box.data = stdout.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }
        process.terminationHandler = { _ in done.signal() }
        guard (try? process.run()) != nil else {
            try? stdout.fileHandleForReading.close()
            try? stdout.fileHandleForWriting.close()
            _ = readGroup.wait(timeout: .now() + 1)
            return nil
        }
        try? stdout.fileHandleForWriting.close()
        if done.wait(timeout: .now() + 120) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 5)
            _ = readGroup.wait(timeout: .now() + 2)
            return nil
        }
        _ = readGroup.wait(timeout: .now() + 5)
        guard process.terminationStatus == 0 else { return nil }
        return String(bytes: box.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func runTool(_ executable: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return 127 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
