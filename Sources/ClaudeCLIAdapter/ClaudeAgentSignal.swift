import CoreDomain
import Foundation

public extension ClaudeActivityResolution {
    /// Claude's own report as the tile's agent signal (TC#80). Only a hook of the current process
    /// proves the channel live; without one (hook missing, failed or not yet run) there is no
    /// signal and the screen fallback reads. The state follows the resolution, so an interrupted
    /// turn the transcript closed is not reported as still working or blocked. Probed on Claude
    /// Code 2.1.323: `PermissionRequest` for Bash and `AskUserQuestion`, `Stop` after a turn.
    func agentSignal(hook: ClaudeHookState?, permission: ClaudePermissionRequest? = nil) -> AgentSignal? {
        guard let hook else { return nil }
        let state: AgentSignal.State = if isBlocked {
            .blocked(permission?.isQuestion == true || hook.event == "Elicitation" ? .question : .permission)
        } else if isWorking {
            .working
        } else if hook.event == "Stop" || hook.event == "StopFailure" {
            .done
        } else {
            .waiting
        }
        return AgentSignal(state: state, reportedAt: hook.reportedAt, channel: .hook)
    }
}
