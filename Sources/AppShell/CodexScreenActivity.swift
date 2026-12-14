import CoreDomain
import Foundation
import Observation
import ProjectFeature
import SessionFeature

/// Codex sessions the orchestrator does not supervise have no fresh thread status; the session
/// catalog is read only on demand. Codex's own terminal says it works ("esc to interrupt"), so
/// the screen is the live signal the sidebar can trust.
@MainActor
@Observable
final class CodexScreenActivity {
    static let shared = CodexScreenActivity()
    private(set) var working: Set<SessionID> = []
    private(set) var waiting: [SessionID: String] = [:]
    private(set) var failedEndpoints: Set<SessionID> = []
    private(set) var usageLimits: [SessionID: UsageLimitObservation] = [:]
    var outOfCreditSessions: Set<SessionID> = [] // published by `observeCodexCreditRefusals` (TC#70)
    /// The screen state of running Claude tiles, published by the question loop only when it changes.
    private(set) var claudeScreens: [SessionID: ClaudeScreenObservation] = [:]
    /// Selections any CLI shows on its screen (permission prompts, approvals, choices), with the
    /// time they first appeared; a selection that stays is one the user has to make.
    private(set) var selections: [SessionID: (prompt: String, since: Date)] = [:]
    static let selectionSettle: TimeInterval = 8
    /// Codex's status line can drop "esc to interrupt" for a moment (a redraw, a sub-agent's turn);
    /// a tile seen working stays so until Codex says the turn ended or the hint stays away this long.
    static let workingHold: TimeInterval = 20
    /// A retained terminal buffer can still contain "esc to interrupt" after a remote CLI lost
    /// its server. Without new terminal output, it is an old observation rather than active work.
    /// Ten minutes, not 90 s: a quiet turn (model thinking, a long command, DeepSeek's sparser
    /// redraws) keeps the hint on an unchanged screen and was wrongly shown as idle after 90 s.
    /// A really lost server is caught by `failedEndpoints` (the reconnect error) or the native
    /// thread status, not by the mere absence of a redraw.
    nonisolated static let unchangedWorkingScreenLimit: TimeInterval = 600
    @ObservationIgnored private var lastWorkingSeen: [SessionID: Date] = [:]
    /// Tiles seen working at least once in this app run; a start that never shows work is silent (TC#326).
    @ObservationIgnored private var everWorked: Set<SessionID> = []
    @ObservationIgnored private var lastWorkingOutputAt: [SessionID: Date] = [:]
    @ObservationIgnored private var lastWorkingScreen: [SessionID: (lifecycle: ObjectIdentifier, sequence: Int)] = [:]
    @ObservationIgnored var screens: [SessionID: Screen] = [:]
    /// Screen reads of the periodic pass (TC#80); `AgentScreenReads` makes them public.
    @ObservationIgnored let reads = AgentScreenReadMeter()
    @ObservationIgnored var outputMarks: [SessionID: OutputMark] = [:]
    /// Reads still being classified off the main thread, by tile; their text is the newest output.
    @ObservationIgnored var classifying: [SessionID: Screen.Read] = [:]
    /// The running off-main classification, if any; tests await it.
    @ObservationIgnored var classification: Task<Void, Never>?
    /// Agent signals reported before this app run (a hook file a reattached tile's CLI wrote while
    /// the app was down) do not stand for the screen; such tiles are read until they report again.
    let signalsTrustedSince: Date
    /// Screen text taken only for Claude's footer, where the periodic pass skips a tile (TC#80).
    @ObservationIgnored var footerReads: [SessionID: Screen.Read] = [:]

    nonisolated static let appStartedAt = ProcessAncestry.startDate(of: getpid()) ?? Date()

    init(signalsTrustedSince: Date = CodexScreenActivity.appStartedAt) {
        self.signalsTrustedSince = signalsTrustedSince
    }

    /// The question loop still visits every running session, including hidden projects. Its
    /// terminal projection changes only with output or size, so reuse the last expensive read.
    func screen(for id: SessionID, lifecycle: TerminalLifecycleController) -> String {
        projection(for: id, lifecycle: lifecycle).text
    }

    func isUsageLimited(_ id: SessionID, lifecycle: TerminalLifecycleController?, isOpenCode: Bool? = nil) -> Bool {
        guard let lifecycle, lifecycle.isRunning else { return false }
        return projection(for: id, lifecycle: lifecycle, isOpenCode: isOpenCode).usageLimited
    }

    /// Text-dependent parsing also stays unchanged between output or size changes. The
    /// working hold and selection settle still advance on each poll using the current time.
    /// A caller that does not name the tile's CLI keeps the kind of the last read of this binding:
    /// a read as Codex would replace an OpenCode tile's screen and drop its selection (TC#80).
    func projection(
        for id: SessionID, lifecycle: TerminalLifecycleController, isClaude: Bool? = nil,
        isOpenCode: Bool? = nil, isAntigravity: Bool? = nil,
    ) -> Screen {
        let known = screens[id].flatMap { $0.lifecycle === lifecycle ? $0 : nil }
        let isClaude = isClaude ?? known?.isClaude ?? false
        let isOpenCode = isOpenCode ?? known?.isOpenCode ?? false
        let isAntigravity = isAntigravity ?? known?.isAntigravity ?? false
        if let cached = screens[id], cached.matches(
            lifecycle, isClaude: isClaude, isOpenCode: isOpenCode, isAntigravity: isAntigravity,
        ) {
            return cached
        }
        // The periodic pass already read this output and classifies it off the main thread; its
        // publication follows within moments, so the same pass does not read it again here.
        if classifying[id] != nil, let cached = screens[id], cached.lifecycle === lifecycle,
           cached.isClaude == isClaude, cached.isOpenCode == isOpenCode, cached.isAntigravity == isAntigravity {
            return cached
        }
        // Local rule overrides take effect with the next output or size change (cached until then).
        let screen = Screen(
            lifecycle: lifecycle, isClaude: isClaude, isOpenCode: isOpenCode, isAntigravity: isAntigravity,
            rules: ScreenStateRuleStore.shared.rules,
        )
        screens[id] = screen
        return screen
    }

    /// The screen text for Claude's footer work: the last read of this binding while no output came
    /// since, otherwise one new read of the text alone (parsed off the main thread by the caller).
    /// A tile whose hook speaks is skipped by the periodic pass, yet its footer can change with the
    /// turn's output ("1 Artifact comment monitor"); so the footer reads after new output (TC#80).
    func footerScreenText(for id: SessionID, lifecycle: TerminalLifecycleController) -> String {
        if let screen = screens[id], screen.lifecycle === lifecycle, screen.sequence == lifecycle.outputSequence {
            return screen.text
        }
        if let read = footerReads[id], read.lifecycle === lifecycle, read.sequence == lifecycle.outputSequence {
            return read.text
        }
        let read = Screen.Read(lifecycle: lifecycle)
        footerReads[id] = read
        return read.text
    }

    func retainScreens(for running: Set<SessionID>) {
        screens = screens.filter { running.contains($0.key) }
        footerReads = footerReads.filter { running.contains($0.key) }
        retainOutputMarks(for: running)
    }

    nonisolated static func isWorking(_ screen: String) -> Bool {
        screen.localizedCaseInsensitiveContains("esc to interrupt")
            && TerminalChoiceParser.codexInputQuestion(in: screen) == nil
    }

    /// The CLI can keep a live PTY after its remote server has gone away. A surviving PID
    /// is not work; a later turn on the same screen supersedes this terminal error.
    nonisolated static func hasFailedEndpoint(_ screen: String) -> Bool {
        let lines = screen.split(whereSeparator: \.isNewline)
        guard let failure = lines.lastIndex(where: {
            $0.contains("Reconnect failed") && $0.contains("check the endpoint, then relaunch")
        }), lines[..<failure].suffix(8).contains(where: { $0.contains("Server connection could not be restored") })
        else { return false }
        return !lines[lines.index(after: failure)...].contains(where: {
            $0.contains("esc to interrupt") || $0.contains("Worked for ")
        })
    }

    @ObservationIgnored private var endLineWhileWorking: [SessionID: Substring?] = [:]

    /// Codex closes a turn with a line like "Worked for 40s • 16:19"; the last one on screen.
    nonisolated static func lastEndLine(_ screen: String) -> Substring? {
        screen.split(whereSeparator: \.isNewline).last { $0.contains("Worked for ") }
    }

    /// Whether the tile counts as working on this screen: it shows the hint, or it did so less than
    /// `workingHold` ago and no new end-of-turn line appeared since (Milonko flipped between ready
    /// and working during one long turn).
    func isWorking(_ id: SessionID, screen: String, now: Date = Date()) -> Bool {
        isWorking(
            id, working: Self.isWorking(screen), endLine: Self.lastEndLine(screen),
            awaitsInput: TerminalChoiceParser.codexInputQuestion(in: screen) != nil, now: now,
        )
    }

    func isWorking(_ id: SessionID, projection: Screen, now: Date = Date()) -> Bool {
        let marker = (lifecycle: ObjectIdentifier(projection.lifecycle), sequence: projection.sequence)
        let changed = lastWorkingScreen[id]?.lifecycle != marker.lifecycle
            || lastWorkingScreen[id]?.sequence != marker.sequence
        if changed {
            lastWorkingScreen[id] = marker
        }
        return isWorking(
            id, working: projection.working, endLine: projection.endLine,
            awaitsInput: projection.inputQuestion != nil, refreshWorkingObservation: changed, now: now,
        )
    }

    /// Whether the tile was seen working at least once in this app run (TC#326).
    func hasWorked(_ id: SessionID) -> Bool {
        everWorked.contains(id)
    }

    nonisolated static func unchangedWorkingScreenIsCurrent(
        lastObservedAt: Date, now: Date, limit: TimeInterval = unchangedWorkingScreenLimit,
    ) -> Bool {
        now.timeIntervalSince(lastObservedAt) < limit
    }

    private func isWorking(
        _ id: SessionID, working: Bool, endLine: Substring?, awaitsInput: Bool,
        refreshWorkingObservation: Bool = true, now: Date,
    ) -> Bool {
        if working {
            if refreshWorkingObservation {
                lastWorkingOutputAt[id] = now
                endLineWhileWorking[id] = endLine
            }
            guard let outputAt = lastWorkingOutputAt[id],
                  Self.unchangedWorkingScreenIsCurrent(lastObservedAt: outputAt, now: now)
            else {
                lastWorkingSeen[id] = nil
                return false
            }
            lastWorkingSeen[id] = now
            everWorked.insert(id)
            return true
        }
        guard let seen = lastWorkingSeen[id], now.timeIntervalSince(seen) < Self.workingHold,
              let previousEndLine = endLineWhileWorking[id], endLine == previousEndLine, !awaitsInput
        else {
            lastWorkingSeen[id] = nil
            endLineWhileWorking[id] = nil
            return false
        }
        return true
    }

    func updateSelections(_ prompts: [SessionID: String], now: Date = Date()) {
        guard prompts.count != selections.count
            || prompts.contains(where: { selections[$0.key]?.prompt != $0.value }) else { return }
        selections = prompts.reduce(into: [:]) { result, entry in
            let since = selections[entry.key].flatMap { $0.prompt == entry.value ? $0.since : nil } ?? now
            result[entry.key] = (entry.value, since)
        }
    }

    /// A selection that has stood long enough to be more than a passing screen.
    func settledSelection(_ sessionID: SessionID, now: Date = Date()) -> String? {
        guard let selection = selections[sessionID],
              now.timeIntervalSince(selection.since) >= Self.selectionSettle else { return nil }
        return selection.prompt
    }

    func update(
        _ current: Set<SessionID>, waiting questions: [SessionID: String] = [:],
        failedEndpoints failures: Set<SessionID> = [],
    ) {
        if current != working {
            working = current
        }
        if questions != waiting {
            waiting = questions
        }
        if failures != failedEndpoints {
            failedEndpoints = failures
        }
    }

    func updateUsageLimits(_ next: [SessionID: UsageLimitObservation]) {
        if next != usageLimits {
            usageLimits = next
        }
    }

    func updateClaudeScreens(_ next: [SessionID: ClaudeScreenObservation]) {
        if next != claudeScreens {
            claudeScreens = next
        }
    }
}
