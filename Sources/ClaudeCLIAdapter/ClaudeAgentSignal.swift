import CoreDomain
import Foundation

public extension ClaudeActivityResolution {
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
