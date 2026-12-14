import CodexAPI
import CoreDomain
import Foundation
import MemoryFeature

struct SessionLaunchArgumentOptions {
    let threadID: String?
    let workingDirectory: URL
    let model: String?
    let reasoningEffort: String?
    let permissions: SessionPermissionConfiguration
    let memory: MemoryPackConfiguration
}

extension SessionCommandCoordinator {
    func launchArguments(
        _ options: SessionLaunchArgumentOptions,
        commander: any CodexSessionCommanding,
    ) throws -> [String] {
        var arguments = commander.runtime.globalArguments
        if let contextWindow = CodexSolContextWindow.limit(for: options.model) {
            arguments += ["-c", "model_context_window=\(contextWindow)"]
        }
        if let reasoningEffort = options.reasoningEffort {
            arguments += ["-c", "model_reasoning_effort=\(reasoningEffort)"]
        }
        // Fast mode chosen in the Cockpit: Codex's "priority" service tier for this thread.
        if let threadID = options.threadID, SessionSpeedStore.isOn(.fast, for: threadID) {
            arguments += ["-c", "service_tier=\"priority\""]
        }
        arguments += options.permissions.commandLineArguments
        arguments += try memoryConfigurator.arguments(for: options.memory)
        arguments += Self.standingInstructionArguments(standingInstruction())
        if let threadID = options.threadID {
            arguments += ["resume", threadID, "-C", options.workingDirectory.path]
        } else {
            arguments += ["-C", options.workingDirectory.path]
        }
        if let model = options.model {
            arguments += ["-m", model]
        }
        return arguments
    }

    /// Codex takes the user's standing instruction as `developer_instructions`. It overrides a value of
    /// the account's config.toml; none sets one (checked 30.09.2026), so the Cockpit's text goes in alone
    /// instead of a merge that would have to parse the account's TOML. Codex 0.159.2 builds it into a
    /// thread's context when the thread first runs: a new session follows it, a resumed thread keeps the
    /// instructions it started with (probed 30.09.2026).
    static func standingInstructionArguments(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        return ["-c", "developer_instructions=\(MemoryLaunchConfigurator.tomlString(text))"]
    }

    /// The standing instruction for a thread the app-server starts before its terminal resumes it (a
    /// handoff target). A fork gets none: codex 0.159.2 accepts the field on `thread/fork` but writes
    /// nothing, the fork continues its source's history and instructions (probed 30.09.2026).
    var nativeDeveloperInstructions: String? {
        let text = standingInstruction()
        return text.isEmpty ? nil : text
    }

    /// The standing instruction, then a role file (D2b); nil when both are empty.
    static func joinedInstructions(_ standing: String?, _ role: String?) -> String? {
        let parts = [standing, role].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }
}
