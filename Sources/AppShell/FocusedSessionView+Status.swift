import CockpitInboxFeature
import Foundation
import ReleaseChannelFeature
import SessionFeature
import UsageFeature

/// The focused session's resolved status and the action its attention button performs.
extension FocusedSessionView {
    var presentationStatus: SessionTilePresentationStatus {
        FocusedSessionStatusResolver.resolve(
            session: session,
            runtime: runtime,
            reference: reference,
            usageState: usageState,
        )
    }

    func perform(_ action: SessionTilePresentationStatus.Action) {
        switch action {
        case .authenticate: sessionActions.authenticate()
        case .repairRestore: sessionActions.repairWorkingDirectory()
        case .reviewTrust: break
        case .resumeGoal: runtime?.confirmGoalResumePrompt()
        case .trustClaudeFolder: runtime?.confirmClaudeTrustPrompt()
        case .retryLocalProcess: sessionActions.retryLocalProcess()
        case .reconnect: sessionActions.reconnect()
        case .closeTile: sessionActions.closeTile()
        }
    }
}
