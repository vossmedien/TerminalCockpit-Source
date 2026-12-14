import CoreDomain
import Foundation
import TerminalAPI

/// Inputs to launch or resume one interactive Antigravity CLI (`agy`) tile.
public struct AntigravitySessionLaunchRequest: Equatable, Sendable {
    public let workingDirectory: URL
    public let isolatedHome: URL?
    public let model: String?
    public let effort: String?
    public let conversationID: String?
    public let permissions: SessionPermissionConfiguration
    public let initialPrompt: String?
    public let agentMode: NativeAgentMode?
    public let skipInterview: Bool

    public init(
        workingDirectory: URL,
        isolatedHome: URL?,
        model: String? = nil,
        effort: String? = nil,
        conversationID: String? = nil,
        permissions: SessionPermissionConfiguration = .safeDefault,
        initialPrompt: String? = nil,
        agentMode: NativeAgentMode? = nil,
        skipInterview: Bool = true,
    ) {
        self.workingDirectory = workingDirectory
        self.isolatedHome = isolatedHome
        self.model = model
        self.effort = effort
        self.conversationID = conversationID
        self.permissions = permissions
        self.initialPrompt = initialPrompt
        self.agentMode = agentMode
        self.skipInterview = skipInterview
    }
}

/// Builds validated `TerminalLaunchConfiguration`s for interactive `agy` PTY sessions.
public struct AntigravityLaunchPlanner: Sendable {
    public init() {}

    public static let efforts = ["low", "medium", "high", "xhigh", "max"]

    /// Effort suffix already encoded in an Antigravity model ID (e.g. `gemini-4-hydrogen-high` -> `high`).
    /// `agy` rejects `--effort` when it disagrees with the suffix encoded in `--model` and falls back to
    /// its default model in interactive mode, so only matching or suffix-free models pass `--effort`.
    public static func embeddedEffort(in model: String) -> String? {
        let lower = model.lowercased()
        return efforts.first { lower.hasSuffix("-\($0)") }
    }

    public func makeConfiguration(
        for request: AntigravitySessionLaunchRequest,
        executable: URL,
        environment baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
    ) -> TerminalLaunchConfiguration {
        let arguments = Self.arguments(for: request)
        let environment = Self.environment(
            isolatedHome: request.isolatedHome,
            base: baseEnvironment,
        )
        return TerminalLaunchConfiguration(
            executable: executable,
            arguments: arguments,
            workingDirectory: request.workingDirectory,
            environment: environment,
            inheritsEnvironment: false,
        )
    }

    public static func arguments(for request: AntigravitySessionLaunchRequest) -> [String] {
        var args: [String] = []
        let trimmedModel = request.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = trimmedModel?.isEmpty == false ? trimmedModel : nil
        if let model {
            args.append(contentsOf: ["--model", model])
        }
        if let effort = request.effort?.trimmingCharacters(in: .whitespacesAndNewlines),
           Self.efforts.contains(effort),
           model.flatMap(Self.embeddedEffort(in:)).map({ $0 == effort }) ?? true {
            args.append(contentsOf: ["--effort", effort])
        }
        switch request.permissions.sandboxMode {
        case .fullAccess:
            args.append("--dangerously-skip-permissions")
        case .workspaceWrite:
            args.append(contentsOf: ["--mode", request.agentMode == .plan ? "plan" : "accept-edits"])
        case .readOnly:
            args.append(contentsOf: ["--mode", "plan"])
        }
        if let conversationID = request.conversationID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !conversationID.isEmpty {
            args.append(contentsOf: ["--conversation", conversationID])
        }
        if let prompt = request.initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
           !prompt.isEmpty {
            let formatted = formattedPrompt(prompt, mode: request.agentMode, skipInterview: request.skipInterview)
            args.append("--prompt-interactive=\(formatted)")
        }
        return args
    }

    public static func formattedPrompt(
        _ prompt: String,
        mode: NativeAgentMode?,
        skipInterview: Bool = true,
    ) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let mode else { return trimmed }
        if hasModeSlashPrefix(trimmed) {
            return trimmed
        }
        return switch mode {
        case .standard:
            trimmed
        case .plan:
            "/plan \(trimmed)"
        case .teamwork:
            skipInterview ? "/teamwork [skip-interview] \(trimmed)" : "/teamwork \(trimmed)"
        case .goal:
            "/goal \(trimmed)"
        }
    }

    private static func hasModeSlashPrefix(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["/teamwork", "/plan", "/goal"].contains { prefix in
            lower == prefix || lower.hasPrefix(prefix + " ") || lower.hasPrefix(prefix + "\n")
        }
    }

    public static func environment(isolatedHome: URL?, base: [String: String]) -> [String: String] {
        var env = base
        let realHome = AntigravityExecutableLocator.realHomePath(environment: base)
        if let isolatedHome {
            env["HOME"] = isolatedHome.path
            if env["GIT_CONFIG_GLOBAL"] == nil {
                env["GIT_CONFIG_GLOBAL"] = "\(realHome)/.gitconfig"
            }
        }
        return env
    }
}
