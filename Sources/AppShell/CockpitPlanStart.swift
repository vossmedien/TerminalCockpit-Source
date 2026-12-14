import CoreDomain
import Foundation

/// The native ways a provider starts in plan mode, verified in a real PTY on 13.10.2026:
/// Claude Code 2.1.296 starts with `--permission-mode plan` (`ClaudeSessionSupport.launchMode`); the
/// Codex CLI 0.162.1 TUI, which also runs DeepSeek and xAI, takes `/plan <prompt>` as one input,
/// switches to Plan mode and sends the prompt, which its thread records without the command. Both end
/// a plan with their own approval dialog; approving it returns the session to its usual mode.
enum CockpitPlanStart {
    static let codexCommand = "/plan "
    /// Manually started Codex tiles whose queued first input still has to enter Plan mode. Kept for
    /// the app run only: after a restart before that input the session starts without a plan.
    @MainActor static var pendingCodexPlans = Set<SessionID>()

    /// The text to type as a tile's input: the first input of a Codex tile without a thread carries
    /// the plan command; Claude gets its plan mode at launch, every later input stays as it is.
    static func typedInput(
        _ text: String, plan: SessionPlanApproval?, claude: Bool, hasThread: Bool,
    ) -> String {
        guard plan != nil, !claude, !hasThread else { return text }
        return codexCommand + text
    }

    /// The plan command in front of a typed first input, if any.
    static func typedPrefix(of typed: String) -> String? {
        typed.hasPrefix(codexCommand) ? codexCommand : nil
    }

    /// The approval dialog of a finished plan: Claude's ExitPlanMode question and Codex's
    /// "Implement this plan?" (wording of the versions above).
    static func isPlanApproval(_ dialog: String) -> Bool {
        approvalMarkers.contains { dialog.localizedCaseInsensitiveContains($0) }
    }

    private static let approvalMarkers = ["has written up a plan and is ready to execute", "Implement this plan?"]

    /// May YOLO approve this plan dialog? Only a plan Jev judged routine; any other goes to the user.
    static func yoloMayApprove(_ dialog: String, approval: SessionPlanApproval?) -> Bool {
        !isPlanApproval(dialog) || approval == .routine
    }
}

extension CockpitRootView {
    /// The plan approval a coordinator-started session was launched with; manual starts have none
    /// recorded, so their plan always goes to the user.
    func planApproval(for session: SessionID) -> SessionPlanApproval? {
        NativeInstructionJournal.shared.records.values.first {
            $0.receipt.target.sessionID == session
                && ($0.receipt.launchPlan?.planApproval != nil || $0.receipt.launchPlan?.agentMode == .plan)
        }?.receipt.launchPlan.map { $0.planApproval ?? .user }
    }
}
