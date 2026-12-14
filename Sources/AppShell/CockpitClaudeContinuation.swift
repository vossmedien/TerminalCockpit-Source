import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// Whether a Claude conversation can be resumed and was in the middle of a turn when its
/// process ended, read off the main thread.
struct ClaudeResumeState: Sendable {
    let canResume: Bool
    let wasWorking: Bool
    /// The native transcript's last activity; nil for a conversation without records.
    let lastActivityAt: Date?
    /// The open goal of the process that ended, read before the next one writes.
    let interruptedGoal: ClaudeInterruptedGoal?

    /// Open background shells and subagents count too: the restart ended them with the process.
    /// Only those of the last process are open; earlier ones end with Claude Code's notice at
    /// the next start. A last reply of "No response requested." or an API error is no turn to go
    /// on with; it stays that way for hours (SampleCrawler, 26.09.).
    init(transcript: ClaudeTranscript?) {
        canResume = transcript != nil
        wasWorking = transcript.map {
            $0.isWorking || !$0.backgroundTaskStarts.isEmpty || !$0.subagentStarts.isEmpty
        } ?? false
        lastActivityAt = transcript?.lastActivity
        interruptedGoal = transcript.flatMap { ClaudeInterruptedGoal(transcript: $0) }
    }

    static func read(sessionID: UUID, directory: URL, configurationDirectory: URL?) async -> Self {
        await Task.detached(priority: .userInitiated) {
            Self(transcript: ClaudeTranscript.read(
                sessionID: sessionID, workingDirectory: directory,
                configurationDirectory: configurationDirectory, tailBytes: 300_000,
            ))
        }.value
    }
}

extension CockpitRootView {
    static let continueAfterRestartMessage =
        "Die Sitzung wurde neu gestartet. Bitte mach dort weiter, wo du vor dem Neustart aufgehört hast. "
            + "Hintergrundaufgaben sind dabei beendet worden: prüfe ihren Stand und starte nötige neu."

    /// A restart ends Claude mid-turn and `--resume` only reopens the conversation; the Cockpit asks
    /// it to go on once its input is ready, as a notice of its own (ADR 0027).
    /// Claude Code itself re-runs a session's own scheduled tasks (CronCreate) on `--resume`, as
    /// meta prompts ("Trading Lab Routinebeobachtung" at every restart on 29.09.); the Cockpit
    /// neither sends nor blocks them.
    func continueInterruptedClaudeTurn(_ sessionID: SessionID) {
        sendToClaudeWhenReady(Self.continueAfterRestartMessage, sessionID: sessionID)
    }

    /// Waits for Claude's input prompt (past a trust question the user answers) and sends the text
    /// as the Cockpit's: over the tile's own socket, else typed with the Cockpit's header.
    /// Ready means Claude drew its status line after this call (also for tiles not on screen,
    /// whose terminal shows no text), or the visible screen shows its input prompt, or the wait
    /// ran out.
    func sendToClaudeWhenReady(_ text: String, sessionID: SessionID, seconds: Int = 180) {
        let delivery = claudeContinuationDelivery(text, sessionID: sessionID, seconds: seconds)
        // A newer continuation of the same tile replaces a waiting one: one tile, one continuation.
        CockpitClaudeContinuations.running[sessionID]?.cancel()
        CockpitClaudeContinuations.running[sessionID] = Task {
            let outcome = await delivery.run()
            // A cancelled one was replaced; the entry is its successor's.
            if !Task.isCancelled {
                CockpitClaudeContinuations.running[sessionID] = nil
            }
            guard outcome == .expired else { return }
            CockpitAccountWorkReserve.shared.inputFeedback[sessionID] = String(
                localized: "Die Fortsetzung hat 24 Stunden gewartet und wird nicht mehr gesendet.", bundle: .main,
            )
        }
    }

    func claudeContinuationDelivery(_ text: String, sessionID: SessionID, seconds: Int) -> ClaudeContinuationDelivery {
        let store = runtimeStore
        // Bound when the continuation was asked for: STOP since then, another account or another
        // conversation ends it.
        let permit = CockpitGlobalStopPolicy.shared.workPermit()
        let bound = workspaceSessions.first { $0.id == sessionID }
        let account = bound?.accountID
        return ClaudeContinuationDelivery(
            readinessTicks: seconds,
            hold: {
                let session = workspaceSessions.first { $0.id == sessionID }
                return Self.claudeContinuationHold(
                    permitCurrent: permit.map(CockpitGlobalStopPolicy.shared.isCurrent) ?? false,
                    boundToAccount: session.map { $0.accountID == account && $0.threadID == bound?.threadID } ?? false,
                    reserve: account.flatMap { CockpitAccountWorkReserve.shared.blocked[$0] },
                    scopeStopped: session.map(scopeStopped) ?? false,
                )
            },
            ready: { since in
                guard let lifecycle = store.runtime(for: sessionID)?.lifecycle,
                      lifecycle.isRunning else { return false }
                let screen = lifecycle.liveScreenText
                let drawn = await Task.detached(priority: .utility) {
                    ClaudeUsageBridge.statusLineDate(forTile: sessionID.rawValue)
                }.value
                return ((drawn ?? .distantPast) > since || screen.contains("❯"))
                    && !ClaudeTrustPrompt.isAwaiting(screen)
            },
            // An idle Claude in a tile out of view neither draws its status line again nor shows
            // text; after the wait it still gets the message, unless a trust question is open.
            mayFallBack: {
                guard let lifecycle = store.runtime(for: sessionID)?.lifecycle,
                      lifecycle.isRunning else { return false }
                guard !ClaudeTrustPrompt.isAwaiting(lifecycle.liveScreenText) else { return false }
                CockpitOrchestrationLog.logger.notice("sending continuation after the readiness wait")
                return true
            },
            showWait: { previous, reason in
                let reserve = CockpitAccountWorkReserve.shared
                guard reason != nil || reserve.inputFeedback[sessionID] == previous else { return }
                reserve.inputFeedback[sessionID] = reason
            },
            send: { try? await sendCockpitNotice(text, to: sessionID) },
        )
    }

    /// Held like any other paused work: the reserve and a scope stop wait, STOP or a rebound tile ends it.
    nonisolated static func claudeContinuationHold(
        permitCurrent: Bool, boundToAccount: Bool, reserve: String?, scopeStopped: Bool,
    ) -> ClaudeContinuationHold {
        guard permitCurrent, boundToAccount else { return .drop }
        if reserve != nil {
            return .wait(String(
                localized: "Die Fortsetzung wartet, bis die Accountreserve wieder Arbeit erlaubt.", bundle: .main,
            ))
        }
        if scopeStopped {
            return .wait(String(localized: "Die Fortsetzung wartet, bis der Stopp aufgehoben ist.", bundle: .main))
        }
        return .go
    }
}

/// The waiting continuation of each Claude tile, so a newer one replaces it instead of both sending.
@MainActor
enum CockpitClaudeContinuations {
    static var running: [SessionID: Task<Void, Never>] = [:]
}
