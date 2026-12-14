import CockpitInboxFeature
import CoreDomain
import SessionFeature

extension CodexScreenActivity {
    struct UsageLimitObservation: Equatable {
        let lifecycle: ObjectIdentifier
        let processIdentifier: Int32?
        let accountID: AccountID
        let threadID: String?
        let isLimited: Bool
        /// The provider refused the last turn for lack of credit (TC#70); never a limit.
        let isCreditRefused: Bool

        @MainActor init(
            session: WorkspaceSession, lifecycle: TerminalLifecycleController, isLimited: Bool,
            isCreditRefused: Bool = false,
        ) {
            self.lifecycle = ObjectIdentifier(lifecycle)
            processIdentifier = lifecycle.processIdentifier
            accountID = session.accountID
            threadID = session.threadID
            self.isLimited = isLimited
            self.isCreditRefused = isCreditRefused
        }

        @MainActor init(session: WorkspaceSession, lifecycle: TerminalLifecycleController, output: NewestOutput) {
            self.init(
                session: session, lifecycle: lifecycle, isLimited: output.usageLimited,
                isCreditRefused: output.creditRefused,
            )
        }
    }

    /// Root rendering observes semantic changes from the existing question loop, never each
    /// terminal output chunk. Action-time `isUsageLimited` still reads the current projection.
    func presentationUsageLimited(for session: WorkspaceSession, lifecycle: TerminalLifecycleController?) -> Bool {
        guard let lifecycle, lifecycle.isRunning else { return false }
        if let observed = publishedUsageLimit(session, lifecycle: lifecycle) {
            return observed.isLimited
        }
        // Initial render and rebinding must classify immediately without subscribing the root
        // to outputSequence; the next question-loop pass publishes this binding's state.
        CockpitFactsClock.markVolatile() // nothing signals the screen's next change
        return CodexUsageLimitNotice.isCurrent(in: lifecycle.liveScreenText)
    }

    /// The same for a credit refusal (TC#70): the tile is blocked, not ready, until a turn works again.
    func presentationCreditRefused(for session: WorkspaceSession, lifecycle: TerminalLifecycleController?) -> Bool {
        guard let lifecycle, lifecycle.isRunning else { return false }
        if let observed = publishedUsageLimit(session, lifecycle: lifecycle) {
            return observed.isCreditRefused
        }
        CockpitFactsClock.markVolatile() // nothing signals the screen's next change
        return CodexUsageLimitNotice.isCreditRefusal(in: lifecycle.liveScreenText)
    }

    private func publishedUsageLimit(
        _ session: WorkspaceSession, lifecycle: TerminalLifecycleController,
    ) -> UsageLimitObservation? {
        guard let observed = usageLimits[session.id], observed == UsageLimitObservation(
            session: session, lifecycle: lifecycle, isLimited: observed.isLimited,
            isCreditRefused: observed.isCreditRefused,
        ) else { return nil }
        return observed
    }

    struct ClaudeScreenObservation: Equatable {
        let lifecycle: ObjectIdentifier
        let processIdentifier: Int32?
        let state: ScreenAgentState

        @MainActor init(lifecycle: TerminalLifecycleController, state: ScreenAgentState) {
            self.lifecycle = ObjectIdentifier(lifecycle)
            processIdentifier = lifecycle.processIdentifier
            self.state = state
        }
    }

    /// Claude's screen state for presentation, as the question loop last published it for this
    /// binding. Only an unpublished binding (first render, a new process) reads the live screen and
    /// marks the facts volatile: a volatile read on every computation kept the facts store from ever
    /// serving (hit 0, volatile 11527 in 10 min on 1893) and the main thread busy.
    func presentationClaudeState(for id: SessionID, lifecycle: TerminalLifecycleController) -> ScreenAgentState {
        if let observed = claudeScreens[id], observed == ClaudeScreenObservation(
            lifecycle: lifecycle,
            state: observed.state,
        ) {
            return observed.state
        }
        CockpitFactsClock.markVolatile() // nothing signals the screen's next change
        return ScreenStateRuleStore.shared.classify(lifecycle.liveScreenText, agent: "claude").state
    }
}

extension CodexScreenActivity.Screen {
    /// The provider refused the last turn for lack of credit (`CodexUsageLimitNotice.isCreditRefusal`).
    var creditRefused: Bool {
        !isClaude && !isOpenCode && CodexUsageLimitNotice.isCreditRefusal(in: text)
    }

    /// The selection the tile shows; an open Claude dialog whose list is out of view is said so,
    /// never guessed at (`showsDialogFrame` holds only for Claude).
    var shownSelection: String? {
        selectionPrompt ?? (showsDialogFrame ? TerminalChoicePage.hiddenListPrompt : nil)
    }
}

extension CodexScreenActivity {
    /// A Codex tile's newest output for the account checks (TC#70). A read still being classified off
    /// the main thread (TC#80) is newer than the tile's last screen; its plain-text checks answer in the
    /// same pass, so a refusal, or a turn that worked again, is not published one pass late.
    @MainActor enum NewestOutput {
        case pending(String)
        case screen(Screen)

        var usageLimited: Bool {
            switch self {
            case let .pending(text): CodexUsageLimitNotice.isCurrent(in: text)
            case let .screen(screen): screen.usageLimited
            }
        }

        var creditRefused: Bool {
            switch self {
            case let .pending(text): CodexUsageLimitNotice.isCreditRefusal(in: text)
            case let .screen(screen): screen.creditRefused
            }
        }

        var endLine: Substring? {
            switch self {
            case let .pending(text): CodexScreenActivity.lastEndLine(text)
            case let .screen(screen): screen.endLine
            }
        }

        var working: Bool {
            switch self {
            case let .pending(text): CodexScreenActivity.isWorking(text)
            case let .screen(screen): screen.working
            }
        }
    }

    func newestOutput(
        for id: SessionID, lifecycle: TerminalLifecycleController, else screen: @autoclosure () -> Screen,
    ) -> NewestOutput {
        guard let pending = classifying[id], pending.lifecycle === lifecycle,
              screens[id].map({ $0.lifecycle !== lifecycle || $0.sequence < pending.sequence }) ?? true
        else { return .screen(screen()) }
        return .pending(pending.text)
    }
}
