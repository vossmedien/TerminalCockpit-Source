import ClaudeCLIAdapter
import CoreDomain

extension ClaudeActivityMonitor {
    static func publishAgentSignals(
        _ resolved: [SessionID: ClaudeActivityResolution], hooks: [SessionID: ClaudeHookState],
        permissions: [SessionID: ClaudePermissionRequest],
    ) {
        AgentSignalBoard.shared.publish(Dictionary(uniqueKeysWithValues: resolved.compactMap { id, resolution in
            resolution.agentSignal(hook: hooks[id], permission: permissions[id]).map { (id, $0) }
        }), channel: .hook)
    }
}
