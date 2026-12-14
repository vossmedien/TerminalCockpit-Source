import AntigravityAdapter
import CoreDomain
import Foundation

/// Per-provider support matrix for native agent modes (`standard`, `plan`, `teamwork`, `goal`).
struct NativeAgentModeSupport: Equatable, Sendable {
    let supportedModes: [NativeAgentMode]
    let supportsSkipInterview: Bool
}

extension RuntimeProviderDescriptor {
    /// Capability matrix per provider (SPEC §3.5), kept separate from `RuntimeProviderDescriptor.swift`.
    static func agentModeSupport(for provider: RuntimeProviderID) -> NativeAgentModeSupport {
        switch provider {
        case .claude:
            NativeAgentModeSupport(supportedModes: [.standard, .plan, .teamwork, .goal], supportsSkipInterview: false)
        case .antigravity:
            NativeAgentModeSupport(supportedModes: [.standard, .plan, .teamwork, .goal], supportsSkipInterview: true)
        case .codex, .deepSeek, .xAI, .openCode:
            NativeAgentModeSupport(supportedModes: [.standard, .plan, .goal], supportsSkipInterview: false)
        default:
            NativeAgentModeSupport(supportedModes: [.standard], supportsSkipInterview: false)
        }
    }

    var agentModeSupport: NativeAgentModeSupport {
        Self.agentModeSupport(for: id)
    }

    func supports(_ mode: NativeAgentMode) -> Bool {
        agentModeSupport.supportedModes.contains(mode)
    }

    /// Formats the initial prompt for providers that enter a native mode via slash command.
    static func nativeModePrompt(
        _ task: String,
        mode: NativeAgentMode,
        provider: RuntimeProviderID,
        skipInterview: Bool = true,
    ) -> String {
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        switch provider {
        case .antigravity:
            return AntigravityLaunchPlanner.formattedPrompt(trimmed, mode: mode, skipInterview: skipInterview)
        case .codex, .deepSeek, .xAI:
            if mode == .plan, !trimmed.lowercased().hasPrefix("/plan ") {
                return "/plan \(trimmed)"
            }
            return trimmed
        default:
            return trimmed
        }
    }

    static func runtimeProviderID(from identifier: String?) -> RuntimeProviderID {
        switch identifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude": .claude
        case "deepseek": .deepSeek
        case "xai": .xAI
        case "opencode": .openCode
        case "antigravity": .antigravity
        default: .codex
        }
    }

    static func provider(for session: WorkspaceSession) -> RuntimeProviderID {
        session.provider
    }
}
