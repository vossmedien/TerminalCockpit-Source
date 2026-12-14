import CodexRuntime
import Foundation
import OrchestrationFeature
import OSLog

extension ClaudeCoordinatorEvaluator {
    func start(
        _ running: Process, input: Pipe, prompt: String, id: UUID,
        localSpawnCallbacks: CodexLocalSpawnCallbackProvider?,
        authorize: (@Sendable () async throws -> Void)?,
        willDispatch: (@Sendable () async throws -> Void)?,
    ) async throws {
        guard !spawnOutcomeUnconfirmed, localSpawnCallbacks != nil || !requiresSpawnAdmission else {
            let reason = spawnOutcomeUnconfirmed ? "unconfirmed" : "unadmitted"
            Self.log.error("claude coordinator refused: spawn \(reason, privacy: .public)")
            throw OrchestrationError.unavailable
        }
        let callbacks = try await localSpawnCallbacks?(spawnAttemptID.uuidString)
        try await authorize?()
        try requireEvaluation(id)
        try callbacks?.begin()
        do { try running.run() }
        catch {
            if let callbacks {
                try finishSpawn(callbacks)
            }
            throw error
        }
        process = running
        if let callbacks {
            try finishSpawn(callbacks)
        }
        try await authorize?()
        try requireEvaluation(id)
        try await willDispatch?()
        try requireEvaluation(id)
        send(prompt, to: input.fileHandleForWriting)
    }

    /// Off the actor: a process that does not read would hold it past every timeout and cancellation
    /// once the prompt outgrows the pipe. A process that exits at once must not raise SIGPIPE in the app.
    private nonisolated func send(_ prompt: String, to input: FileHandle) {
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        DispatchQueue.global(qos: .utility).async {
            try? input.write(contentsOf: Data(prompt.utf8))
            try? input.close()
        }
    }

    private func finishSpawn(_ callbacks: CodexLocalSpawnCallbacks) throws {
        do {
            try callbacks.finish()
            spawnAttemptID = UUID()
        } catch {
            spawnOutcomeUnconfirmed = true
            throw error
        }
    }
}

/// TC#155c: a fresh `claude -p` process reads only tools and system prompt from the cache, so the message of
/// every call was written to the cache and never read again (25.5 % cache share at build 2043). A controller
/// call therefore continues one session per cached prefix and account with `--resume`: the earlier calls
/// come from the cache and only the delta since the last call is new (probe 06.12.2026, Claude Code 2.1.337:
/// 41 197 tokens read, 252 written). A new session starts on the first call, when the controller asks for
/// one (context limit), after the cache TTL and after a failed call.
struct CoordinatorSession {
    let id: UUID
    var lastRun: Date
    /// Seconds the session's cache lives after its last write (3600 on a subscription within its limits).
    var ttl: TimeInterval
    /// The last full message: the base of the next delta.
    var message: String
    var runs: Int
}

struct CoordinatorSessionPlan {
    enum Start: String {
        case resumed
        case firstInRun = "first_in_run"
        /// The controller's context limit.
        case requested
        case ttlExpired = "ttl_expired"
        /// No control line (a summary, a one-shot start): no session at all.
        case oneShot = "one_shot"
    }

    let key: String?
    let id: UUID?
    let start: Start
    let message: String
    let trigger: String?
    let delta: OrchestrationPromptDelta?
    let runs: Int

    func arguments(_ base: [String]) -> [String] {
        guard let id else { return base }
        let flags = [start == .resumed ? "--resume" : "--session-id", id.uuidString.lowercased()]
        return base.flatMap { $0 == "--no-session-persistence" ? flags : [$0] }
    }
}

extension ClaudeCoordinatorEvaluator {
    /// One `claude -p` process: starts it, sends the message and decodes the answer.
    func run(
        _ executable: URL, arguments: [String], message: String, configuration: URL?, id: UUID,
        localSpawnCallbacks: CodexLocalSpawnCallbackProvider?, authorize: (@Sendable () async throws -> Void)?,
        willDispatch: (@Sendable () async throws -> Void)?,
    ) async throws -> Decoded {
        // One file per run: evaluations may overlap across awaits.
        let errorLog = neutralDirectory.appending(path: "coordinator-stderr-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: errorLog) }
        let input = Pipe(), output = Pipe()
        let running = try makeProcess(
            executable, arguments: arguments,
            configuration: configuration, input: input, output: output, errorLog: errorLog,
        )
        let exited = CoordinatorProcessOutput.observeExit(of: running)
        defer {
            if process === running {
                process = nil
            }
            if running.isRunning {
                running.terminate()
            }
        }
        try await start(
            running, input: input, prompt: message, id: id,
            localSpawnCallbacks: localSpawnCallbacks, authorize: authorize, willDispatch: willDispatch,
        )
        let data = try await CoordinatorProcessOutput.read(output, from: running, exited: exited, timeout: Self.timeout)
        try requireEvaluation(id)
        return try settled(data, status: running.terminationStatus, errorLog: errorLog)
    }

    /// A run started this close to the cache's end would find it gone by its first request.
    static let sessionTTLMargin: TimeInterval = 120
    /// Input of one run (summed over its requests) above which its session ends. Checked per session, so
    /// the assessment session and the chat session rotate on their own; stays below a 200 k context window
    /// so Claude Code never compacts the history a delta relies on.
    static let sessionContextLimit = 150_000

    static func sessionStart(previous: CoordinatorSession?, fresh: Bool, now: Date) -> CoordinatorSessionPlan.Start {
        guard let previous else { return .firstInRun }
        if fresh {
            return .requested
        }
        return now.timeIntervalSince(previous.lastRun) > previous.ttl - sessionTTLMargin ? .ttlExpired : .resumed
    }

    func planSession(
        _ layout: OrchestrationPromptLayout, fingerprint: String, configuration: URL?, now: Date,
    ) -> CoordinatorSessionPlan {
        guard let trigger = layout.trigger else {
            return .init(key: nil, id: nil, start: .oneShot, message: layout.message, trigger: nil, delta: nil, runs: 0)
        }
        let key = fingerprint + "|" + (configuration?.path ?? "-")
        let previous = sessions[key]
        let start = Self.sessionStart(previous: previous, fresh: layout.startsFreshSession, now: now)
        guard start == .resumed, let previous else {
            return .init(
                key: key, id: UUID(), start: start, message: layout.message, trigger: trigger, delta: nil, runs: 0,
            )
        }
        let delta = OrchestrationPromptDelta(layout.message, after: previous.message)
        return .init(
            key: key, id: previous.id, start: start, message: delta?.message ?? layout.message, trigger: trigger,
            delta: delta, runs: previous.runs,
        )
    }

    /// Keeps the session for the next call; sessions past their TTL are forgotten.
    func keepSession(
        _ plan: CoordinatorSessionPlan, layout: OrchestrationPromptLayout, result: Decoded, started: Date,
    ) {
        guard let key = plan.key, let id = plan.id else { return }
        sessions = sessions.filter { started.timeIntervalSince($0.value.lastRun) < $0.value.ttl }
        let usage = result.usage
        guard (usage.input + usage.cachedInput + usage.cacheWrite) / max(result.turns ?? 1, 1)
            < Self.sessionContextLimit
        else {
            sessions[key] = nil
            return
        }
        let ttl = result.cacheTTL ?? sessions[key]?.ttl ?? 300
        sessions[key] = CoordinatorSession(
            id: id, lastRun: started, ttl: ttl, message: layout.message, runs: plan.runs + 1,
        )
    }
}
