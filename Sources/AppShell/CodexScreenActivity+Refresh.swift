import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    func refreshCodexScreenActivity(readsNewOutput: Bool = true) {
        ScreenStateRuleStore.shared.refreshIfNeeded()
        let activity = CodexScreenActivity.shared, signals = AgentSignalBoard.shared
        let tiles = workspaceSessions.compactMap { session -> CodexScreenActivity.PassTile? in
            guard let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning
            else { return nil }
            return .init(
                id: session.id, lifecycle: lifecycle, isClaude: session.isClaudeSession,
                isOpenCode: session.isOpenCodeSession, isAntigravity: session.isAntigravitySession,
            )
        }
        let running = Set(tiles.map(\.id))
        signals.retain(running)
        let screens = activity.periodicScreens(tiles, signals: signals, readsNewOutput: readsNewOutput) { [self] in
            let before = (activity.waiting, activity.selections.mapValues(\.prompt))
            refreshCodexScreenActivity(readsNewOutput: false)
            // A question or selection the classification found reaches the cards now, not a pass later.
            if before.0 != activity.waiting || before.1 != activity.selections.mapValues(\.prompt) {
                refreshQuestionCenter()
                Task { await publishQuestionsToCompanion() }
            }
        }
        var pass = CodexScreenPass(activity: activity, running: running, screens: screens)
        for session in workspaceSessions where running.contains(session.id) {
            let signal = signals.signal(for: session.id)
            if let screen = screens[session.id] {
                pass.observe(screen, of: session, signal: signal)
            } else {
                pass.keep(session, signal: signal)
            }
        }
        activity.retainScreens(for: running)
        activity.update(pass.busy, waiting: pass.waiting, failedEndpoints: pass.failedEndpoints)
        publishCodexUsageLimits(pass.usageLimits)
        activity.updateClaudeScreens(pass.claudeScreens)
        activity.updateSelections(pass.selections)
        continueClaudeLimitMenusAfterReset()
        refreshModelCapacityRecovery()
    }
}

/// What one periodic pass publishes, gathered tile by tile.
@MainActor
struct CodexScreenPass {
    let activity: CodexScreenActivity
    var busy = Set<SessionID>(), failedEndpoints = Set<SessionID>()
    var waiting: [SessionID: String] = [:]
    var selections: [SessionID: String] = [:]
    var usageLimits: [SessionID: CodexScreenActivity.UsageLimitObservation]
    var claudeScreens: [SessionID: CodexScreenActivity.ClaudeScreenObservation]

    /// A tile its signal speaks for keeps its last screen observations (limits, endpoint, Claude's
    /// screen state); only output it was not read for could change them.
    init(activity: CodexScreenActivity, running: Set<SessionID>, screens: [SessionID: CodexScreenActivity.Screen]) {
        self.activity = activity
        usageLimits = activity.usageLimits.filter { running.contains($0.key) && screens[$0.key] == nil }
        claudeScreens = activity.claudeScreens.filter { running.contains($0.key) && screens[$0.key] == nil }
    }

    mutating func keep(_ session: WorkspaceSession, signal: AgentSignal?) {
        if signal?.state == .working, !session.isClaudeSession {
            busy.insert(session.id)
        }
        if activity.failedEndpoints.contains(session.id),
           Self.failureStands(readAt: activity.screens[session.id]?.readAt, signal: signal) {
            failedEndpoints.insert(session.id)
        }
    }

    static func failureStands(readAt: Date?, signal: AgentSignal?) -> Bool {
        guard let signal, !signal.isBlocked else { return true }
        return readAt.map { signal.reportedAt <= $0 } ?? false
    }

    mutating func observe(
        _ screen: CodexScreenActivity.Screen, of session: WorkspaceSession, signal: AgentSignal? = nil,
    ) {
        let lifecycle = screen.lifecycle
        selections[session.id] = screen.shownSelection
        if let state = screen.claudeState {
            claudeScreens[session.id] = .init(lifecycle: lifecycle, state: state)
        }
        guard !session.isClaudeSession else { return }
        usageLimits[session.id] = .init(
            session: session, lifecycle: lifecycle,
            output: activity.newestOutput(for: session.id, lifecycle: lifecycle, else: screen),
        )
        if screen.failedEndpoint, Self.failureStands(readAt: screen.readAt, signal: signal) {
            failedEndpoints.insert(session.id)
            return
        }
        let match = screen.classification.fallbackMatch ?? .unknown
        switch activity.fallback(for: screen, session: session.id, match: match) {
        case let .waiting(prompt):
            if CodexScreenActivity.screenWaits(
                signal: signal, openCodeDialog: session.isOpenCodeSession ? match : nil,
            ) {
                waiting[session.id] = prompt
            }
        case .busy:
            busy.insert(session.id)
        case .none:
            break
        }
    }
}
