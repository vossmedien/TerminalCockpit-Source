import CodexAppServerProtocol
import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature
import OSLog

/// Runs one read-only coordinator assessment through the user's Claude Code subscription.
/// No MCP servers or user settings, and no tools beyond the read-only insight
/// (`ClaudeCoordinatorReadAccess`); provider routing variables are removed so that a host API key or
/// gateway cannot silently change billing. A controller call (one with a control line) continues a persistent
/// session per cached prefix and account (TC#155c, `planSession`); every other run keeps no session.
actor ClaudeCoordinatorEvaluator {
    static let threadPrefix = "claude-code-coordinator-"
    static let timeout: Duration = .seconds(600)
    static let allowedEnvironment: Set = ["HOME", "USER", "LOGNAME", "PATH", "LANG", "TMPDIR", "SHELL"]
    static let log = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "orchestration")

    let neutralDirectory: URL
    /// Resolved before every run: the coordinator follows the account chosen at that moment and
    /// throws instead of falling back to `~/.claude` when none is chosen.
    private let configurationDirectory: @Sendable () async throws -> URL?
    private let executableProvider: @Sendable () -> URL?
    /// Resolved only for the user's own chat question (review aec9bce3, P1-1), and then before every such
    /// run, so a newly registered project is readable at the next question.
    private let readAccess: @Sendable () async -> ClaudeCoordinatorReadAccess?
    /// The coordinator never launches without resource admission (RM-02); a one-shot summary
    /// evaluator, like its Codex counterpart, launches without one when none is configured.
    let requiresSpawnAdmission: Bool
    var process: Process?
    var spawnOutcomeUnconfirmed = false
    var spawnAttemptID = UUID()
    private var evaluationID: UUID?
    /// Failed runs in a row; see `settleRunFailure`.
    var runFailures = 0
    var cumulativeTokens = 0
    var cumulativeUsage = TokenUsage.zero
    /// The last run per cached prefix kind (chat with reads, assessment without), for the usage log.
    var cachePrefixes: [Bool: CachePrefix] = [:]
    /// TC#155c: the live coordinator session per cached prefix and account (`sessionKey`).
    var sessions: [String: CoordinatorSession] = [:]
    /// One usage key per app run: the controller only counts increases per key.
    let runThreadID = threadPrefix + UUID().uuidString

    init(
        neutralDirectory: URL, configurationDirectory: URL? = nil,
        executable: @escaping @Sendable () -> URL? = ClaudeCoordinatorEvaluator.executable,
        requiresSpawnAdmission: Bool = true,
    ) {
        self.init(
            neutralDirectory: neutralDirectory,
            resolveConfiguration: { configurationDirectory },
            executable: executable, requiresSpawnAdmission: requiresSpawnAdmission,
        )
    }

    init(
        neutralDirectory: URL, resolveConfiguration: @escaping @Sendable () async throws -> URL?,
        executable: @escaping @Sendable () -> URL? = ClaudeCoordinatorEvaluator.executable,
        requiresSpawnAdmission: Bool = true,
        readAccess: @escaping @Sendable () async -> ClaudeCoordinatorReadAccess? = { nil },
    ) {
        self.readAccess = readAccess
        self.requiresSpawnAdmission = requiresSpawnAdmission
        configurationDirectory = resolveConfiguration
        self.neutralDirectory = neutralDirectory
        executableProvider = executable
    }

    func evaluate(
        prompt: String, model: OrchestrationModelSelection, reads: OrchestrationCoordinatorReads = .none,
        localSpawnCallbacks: CodexLocalSpawnCallbackProvider? = nil,
        authorize: (@Sendable () async throws -> Void)? = nil,
        willDispatch: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> OrchestrationAssessment {
        try requireIdle()
        guard let executable = executableProvider() else { throw OrchestrationError.unavailable }
        let configuration = try await configurationDirectory()
        let granted = await access(for: reads)
        let id = UUID()
        evaluationID = id
        defer {
            if evaluationID == id {
                evaluationID = nil
            }
        }
        try FileManager.default.createDirectory(at: neutralDirectory, withIntermediateDirectories: true)
        let schema = try evaluationSchema()
        // The stable rules go into the cached system prompt; only the rest is sent as the message.
        let layout = OrchestrationPromptLayout(prompt)
        let arguments = Self.arguments(model: model, schema: schema, readAccess: granted, rules: layout.stable)
        let started = Date.now, fingerprint = Self.prefixFingerprint(arguments)
        let plan = planSession(layout, fingerprint: fingerprint, configuration: configuration, now: started)
        let result: Decoded
        do {
            result = try await run(
                executable, arguments: plan.arguments(arguments), message: plan.message,
                configuration: configuration, id: id, localSpawnCallbacks: localSpawnCallbacks, authorize: authorize,
                willDispatch: willDispatch,
            )
        } catch {
            dropSession(plan, after: error)
            throw error
        }
        keepSession(plan, layout: layout, result: result, started: started)
        logCacheUse(result, fingerprint: fingerprint, access: granted, started: started, plan: plan)
        return recordAssessment(result, model: model)
    }

    /// Every other run, and any origin not named here, gets `--tools ""`.
    func access(for reads: OrchestrationCoordinatorReads) async -> ClaudeCoordinatorReadAccess? {
        switch reads {
        case .userQuestion: await readAccess()
        case .none: nil
        }
    }

    private func requireIdle() throws {
        let running = evaluationID != nil, spawned = process != nil
        guard running || spawned else { return }
        Self.log.notice("claude coordinator busy: run \(running), process \(spawned)")
        throw OrchestrationError.unavailable
    }

    func requireEvaluation(_ id: UUID) throws {
        try Task.checkCancellation()
        guard evaluationID == id else { throw CancellationError() }
    }

    func makeProcess(
        _ executable: URL, arguments: [String], configuration: URL?, input: Pipe, output: Pipe, errorLog: URL,
    ) throws -> Process {
        let running = Process()
        running.executableURL = executable
        running.currentDirectoryURL = neutralDirectory
        running.arguments = arguments
        running.environment = ProcessInfo.processInfo.environment.filter { Self.allowedEnvironment.contains($0.key) }
        if let configuration {
            running.environment?["CLAUDE_CONFIG_DIR"] = configuration.path
        }
        running.standardInput = input
        running.standardOutput = output
        // Kept only for the failure log: why Claude refused is otherwise invisible.
        FileManager.default.createFile(atPath: errorLog.path, contents: nil)
        running.standardError = try FileHandle(forWritingTo: errorLog)
        return running
    }

    func cancel() {
        evaluationID = nil
        if let process {
            CoordinatorProcessOutput.end(process)
        }
    }

    /// `rules` is the prompt's stable part (`OrchestrationPromptLayout`); the read instructions, which only
    /// the user's own questions get, come last so they do not change the cached prefix before them.
    static func arguments(
        model: OrchestrationModelSelection, schema: String, readAccess: ClaudeCoordinatorReadAccess? = nil,
        rules: String? = nil,
    ) -> [String] {
        let reads = readAccess.flatMap { $0.directories.isEmpty ? nil : $0 }
        let instructions = CodexOrchestrationRuntime.evaluationInstructions
            + (rules.map { "\n" + $0 } ?? "")
            + (reads.map { "\n" + $0.instructions } ?? "")
        // Without tools the permission mode guards nothing; with the read-only insight `dontAsk` denies every
        // read outside the added folders (probed 25.10.2026, Claude Code 2.1.310). Plan mode would add Claude
        // Code's "do not act" instruction, and the coordinator then refused every proposed action.
        let mode = reads == nil ? "default" : "dontAsk"
        var arguments = ["-p", "--output-format", "json", "--model", model.model, "--system-prompt", instructions]
            + (reads?.arguments ?? ["--tools", ""]) + [
                "--strict-mcp-config", "--setting-sources", "",
                "--disable-slash-commands", "--no-session-persistence", "--permission-mode", mode,
                "--json-schema", schema,
            ]
        if let effort = model.reasoningEffort {
            arguments += ["--effort", effort]
        }
        return arguments
    }

    static func executable() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    struct Decoded {
        let findings: [OrchestrationFinding]
        let usage: TokenUsage
        let reply: String?
        /// The model that produced most of the output, from Claude's per-model usage.
        let model: String?
        /// Seconds the run's cache writes live (3600 or 300); nil when it wrote none.
        var cacheTTL: TimeInterval?
        /// API requests in the run; from the second on, a run reads what its first one wrote.
        var turns: Int?
    }

    static func decodeOrLog(_ data: Data, status: Int32, errorLog: URL) throws -> Decoded {
        do {
            if isRateLimited(data) {
                throw OrchestrationError.providerRateLimited
            }
            guard status == 0, !reportsError(data) else { throw runFailure(data) }
            return try decode(data)
        } catch {
            logFailure(status: status, output: data, errorLog: errorLog)
            throw error
        }
    }

    static func decode(_ data: Data) throws -> Decoded {
        if isRateLimited(data) {
            throw OrchestrationError.providerRateLimited
        }
        guard let envelope = try? JSONDecoder().decode(ClaudePrintEnvelope.self, from: data), !envelope.isError,
              let output = envelope.structuredOutput
        else { throw OrchestrationError.invalidAssessment }
        let findings = CodexOrchestrationRuntime.usable(output.findings)
        let usage = envelope.usage
        let breakdown = TokenUsage(
            input: usage?.input ?? 0, cachedInput: usage?.cacheRead ?? 0, cacheWrite: usage?.cacheCreation ?? 0,
            output: usage?.output ?? 0,
        )
        let model = envelope.modelUsage?.max { $0.value.outputTokens ?? 0 < $1.value.outputTokens ?? 0 }?.key
        return .init(
            findings: findings, usage: breakdown, reply: envelope.structuredOutput?.reply, model: model,
            cacheTTL: usage?.cacheWrites?.ttl, turns: envelope.turns,
        )
    }
}

private struct ClaudePrintUsage: Decodable {
    let input: Int?
    let cacheCreation: Int?
    let cacheRead: Int?
    let output: Int?
    let cacheWrites: ClaudePrintCacheWrites?

    enum CodingKeys: String, CodingKey {
        case cacheWrites = "cache_creation"
        case input = "input_tokens"
        case cacheCreation = "cache_creation_input_tokens"
        case cacheRead = "cache_read_input_tokens"
        case output = "output_tokens"
    }
}

private struct ClaudePrintOutput: Decodable {
    let findings: [OrchestrationFinding]
    let reply: String?
}

private struct ClaudePrintModelUsage: Decodable {
    let outputTokens: Int?
}

private struct ClaudePrintEnvelope: Decodable {
    let isError: Bool
    let structuredOutput: ClaudePrintOutput?
    let usage: ClaudePrintUsage?
    let modelUsage: [String: ClaudePrintModelUsage]?
    let turns: Int?

    enum CodingKeys: String, CodingKey {
        case turns = "num_turns"
        case isError = "is_error"
        case structuredOutput = "structured_output"
        case usage, modelUsage
    }
}
