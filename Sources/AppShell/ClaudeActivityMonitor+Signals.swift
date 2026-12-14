import ClaudeCLIAdapter
import CoreDomain

extension ClaudeActivityMonitor {
    /// Claude's hooks are the tiles' agent signal (TC#80, ADR 0060); a tile without a hook of this
    /// process has none, so the periodic pass falls back to its screen.
    static func publishAgentSignals(
        _ resolved: [SessionID: ClaudeActivityResolution], hooks: [SessionID: ClaudeHookState],
        permissions: [SessionID: ClaudePermissionRequest],
    ) {
        AgentSignalBoard.shared.publish(Dictionary(uniqueKeysWithValues: resolved.compactMap { id, resolution in
            resolution.agentSignal(hook: hooks[id], permission: permissions[id]).map { (id, $0) }
        }), channel: .hook)
    }
}
