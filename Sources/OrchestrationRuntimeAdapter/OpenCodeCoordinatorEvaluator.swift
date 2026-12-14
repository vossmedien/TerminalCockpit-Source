import CoreDomain
import Foundation
import OpenCodeAdapter
import OrchestrationFeature
import OSLog

/// One read-only coordinator assessment through the OpenCode CLI (`opencode run --format json`).
/// OpenCode has no structured-output flag, so the required JSON shape is appended to the prompt and
/// the assistant's text is decoded afterwards. The run uses the account's isolated home, so the Go
/// plan's login stays with the Cockpit profile and never touches `~`. The home is resolved per run
/// (the first signed-in account); without one the run is refused, never started in another home.
actor OpenCodeCoordinatorEvaluator {
    static let threadPrefix = "opencode-coordinator-"
    static let timeout: Duration = .seconds(600)
    static let allowedEnvironment: Set = ["HOME", "USER", "LOGNAME", "PATH", "LANG", "TMPDIR", "SHELL"]
    static let log = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "orchestration")

    let neutralDirectory: URL
    private let homeProvider: @Sendable () -> URL?
    private let executableProvider: @Sendable () -> URL?
    /// One usage key per app run: the controller only counts increases per key.
    let runThreadID = threadPrefix + UUID().uuidString
    var process: Process?
    private var evaluationID: UUID?
    private(set) var cumulativeTokens = 0
    private(set) var cumulativeUsage = TokenUsage.zero

    init(
        neutralDirectory: URL, home: @escaping @Sendable () -> URL?,
        executable: @escaping @Sendable () -> URL? = OpenCodeCoordinatorEvaluator.executable,
    ) {
        self.neutralDirectory = neutralDirectory
        homeProvider = home
        executableProvider = executable
    }

    func evaluate(
        prompt: String, model: OrchestrationModelSelection,
        authorize: @escaping @Sendable () async throws -> Void,
        willDispatch: @escaping @Sendable () async throws -> Void = {},
    ) async throws -> OrchestrationAssessment {
        guard evaluationID == nil, process == nil,
              let executable = executableProvider() else { throw OrchestrationError.unavailable }
        guard let home = homeProvider() else { throw OrchestrationError.openCodeAccountMissing }
        let id = UUID()
        evaluationID = id
        defer {
            if evaluationID == id {
                evaluationID = nil
            }
        }
        try FileManager.default.createDirectory(at: neutralDirectory, withIntermediateDirectories: true)
        try await authorize()
        try Task.checkCancellation()

        let invocation = try makeInvocation(
            executable: executable, home: home, model: model, prompt: OrchestrationPromptLayout(prompt).joined,
        )
        process = invocation.process
        defer { finish(invocation) }
        try await willDispatch()
        try requireEvaluation(id)
        do {
            try invocation.process.run()
        } catch {
            throw OrchestrationError.unavailable
        }
        let data = try await CoordinatorProcessOutput.read(
            invocation.output, from: invocation.process, exited: invocation.exited, timeout: Self.timeout,
        )
        try requireEvaluation(id)
        let (output, threadID) = try Self.decode(
            data: data, status: invocation.process.terminationStatus, errorLog: invocation.errorLog,
        )
        return recordAssessment(output, model: model, threadID: threadID)
    }

    func cancel() {
        evaluationID = nil
        if let process {
            CoordinatorProcessOutput.end(process)
        }
    }

    private func requireEvaluation(_ id: UUID) throws {
        try Task.checkCancellation()
        guard evaluationID == id else { throw CancellationError() }
    }

    private func recordAssessment(
        _ output: Output, model: OrchestrationModelSelection, threadID: String?,
    ) -> OrchestrationAssessment {
        OrchestrationAssessment(
            threadID: threadID ?? runThreadID, findings: CodexOrchestrationRuntime.usable(output.findings),
            tokensUsed: cumulativeTokens, reply: output.reply, usage: cumulativeUsage, model: model.model,
        )
    }

    struct Output: Decodable {
        let findings: [OrchestrationFinding]
        let reply: String?
    }
}

extension OpenCodeCoordinatorEvaluator {
    struct Invocation {
        let process: Process
        let exited: DispatchSemaphore
        let output: Pipe
        let errorLog: URL
    }

    func makeInvocation(
        executable: URL, home: URL, model: OrchestrationModelSelection, prompt: String,
    ) throws -> Invocation {
        let running = Process()
        running.executableURL = executable
        running.currentDirectoryURL = neutralDirectory
        running.arguments = Self.arguments(model: model, prompt: prompt)
        running.environment = Self.environment(home: home)
        let output = Pipe()
        running.standardOutput = output
        let errorLog = neutralDirectory.appending(path: "opencode-coordinator-stderr-\(UUID().uuidString).txt")
        FileManager.default.createFile(atPath: errorLog.path, contents: nil)
        running.standardError = try FileHandle(forWritingTo: errorLog)
        let exited = CoordinatorProcessOutput.observeExit(of: running)
        return .init(process: running, exited: exited, output: output, errorLog: errorLog)
    }

    func finish(_ invocation: Invocation) {
        if process === invocation.process {
            process = nil
        }
        if invocation.process.isRunning {
            invocation.process.terminate()
        }
        try? FileManager.default.removeItem(at: invocation.errorLog)
    }

    static func arguments(model: OrchestrationModelSelection, prompt: String) -> [String] {
        [
            "run", "--format", "json", "--auto", "--model", model.model, "--",
            prompt + "\n\n" + outputInstructions,
        ]
    }

    static func environment(home: URL) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { allowedEnvironment.contains($0.key) }
        let path = home.standardizedFileURL.path
        environment["HOME"] = path
        environment["XDG_CONFIG_HOME"] = path + "/.config"
        environment["XDG_DATA_HOME"] = path + "/.local/share"
        environment["XDG_CACHE_HOME"] = path + "/.cache"
        environment["XDG_STATE_HOME"] = path + "/.local/state"
        environment["OPENCODE_DISABLE_AUTOUPDATE"] = "1"
        environment["OPENCODE_DISABLE_CLAUDE_CODE"] = "1"
        return environment
    }

    /// The CLI without a structured-output flag: the shape is part of the prompt.
    static var outputInstructions: String {
        let statuses = OrchestrationTaskStatus.allCases.map(\.rawValue).joined(separator: "|")
        return """
        Return exactly one JSON object, no prose and no code fences:
        {"findings": [], "reply": "<answer or null>"}
        Each entry of findings must contain exactly these keys: taskID (UUID), status (\(statuses)), \
        summary (string), reason (string), proposal (string|null), model (string|null), effort \
        (string|null), evidence (string array), effectiveActionIDs (UUID array|null), delegation \
        (object|null), wrapUp (boolean), answersQuestion (boolean), userQuestion (string|null), \
        userQuestionReason (string|null), suggestedOptions (string array|null).
        Use an empty findings array when no task needs a finding. Put the user-facing answer into reply.
        """
    }

    static func decode(data: Data, status: Int32, errorLog: URL) throws -> (Output, String?) {
        let text = assistantText(data)
        guard !isRateLimited(data) else { throw OrchestrationError.providerRateLimited }
        guard status == 0, let json = jsonObject(in: text.text) else {
            logFailure(status: status, data: data, text: text.text, errorLog: errorLog)
            throw OrchestrationError.invalidAssessment
        }
        do {
            return try (JSONDecoder().decode(Output.self, from: json), text.sessionID)
        } catch {
            logFailure(status: status, data: data, text: text.text, errorLog: errorLog)
            throw OrchestrationError.invalidAssessment
        }
    }

    struct AssistantText {
        let text: String
        let sessionID: String?
    }

    static func assistantText(_ data: Data) -> AssistantText {
        var texts: [String] = []
        var sessionID: String?
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let event = try? JSONDecoder().decode(StreamEvent.self, from: Data(line)) else { continue }
            if let id = event.sessionID {
                sessionID = id
            }
            if event.type == "text", let text = event.part?.text {
                texts.append(text)
            }
        }
        return .init(text: texts.joined(), sessionID: sessionID)
    }

    struct StreamEvent: Decodable {
        let type: String?
        let sessionID: String?
        let part: Part?

        struct Part: Decodable {
            let type: String?
            let text: String?
        }
    }

    /// The first `{` to the last `}` of the answer, so a fenced block still decodes.
    static func jsonObject(in text: String) -> Data? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else {
            return nil
        }
        return Data(text[start ... end].utf8)
    }

    static func isRateLimited(_ data: Data) -> Bool {
        let text = (String(bytes: data, encoding: .utf8) ?? "").lowercased()
        return text.contains("provider.free-limit") || text.contains("free usage limit")
            || text.contains("usage limit reached")
    }

    static func logFailure(status: Int32, data: Data, text: String, errorLog: URL) {
        let stderr = (try? String(contentsOf: errorLog, encoding: .utf8)).map { String($0.suffix(300)) } ?? ""
        let summary = "exit \(status) bytes \(data.count) answer \(text.count) stderr \(stderr)"
        log.error("opencode coordinator failed: \(summary, privacy: .public)")
    }

    static func executable() -> URL? {
        OpenCodeExecutableLocator.locate(environment: ProcessInfo.processInfo.environment)
    }
}
