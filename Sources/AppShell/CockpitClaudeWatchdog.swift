import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// Keeps Claude sessions with a goal moving. Claude can stop without finishing: a lost
/// connection whose retry a restart cut off, or a background result it answers with "No response
/// requested." Its goal hook only acts at the end of a turn, so an idle session stays idle.
@MainActor
enum CockpitClaudeWatchdog {
    static let message = "Bitte mach an deinem Ziel weiter. Wartest du auf Hintergrundaufgaben, prüfe ihren Stand "
        + "und arbeite mit den Ergebnissen weiter."
    static let afterFailure: TimeInterval = 3 * 60
    static let afterSilence: TimeInterval = 20 * 60
    static let spacing: TimeInterval = 30 * 60
    static var lastNudge: [UUID: Date] = [:]
    /// Nudges in a row that the session answered only briefly, e.g. by naming its blocker again.
    static var unanswered: [UUID: Int] = [:]
    /// The goal's wording at each conversation's last nudge.
    static var nudgedGoal: [UUID: String] = [:]
    /// Goal state per conversation, kept because the notice that set it may lie far back.
    static var knownGoal: [UUID: Bool] = [:]
    static var lastRun = Date.distantPast
    /// When this run restored each conversation's Claude process, until it worked again.
    static var restoredAt: [UUID: Date] = [:]

    /// A goal that is neither achieved nor waiting for the usage limit, in a session that has been
    /// silent for a while: briefly after a failed turn, longer otherwise, at most every half hour
    /// and less often while the nudges change nothing.
    static func needsNudge(
        _ transcript: ClaudeTranscript, conversation: UUID, restoredAt: Date? = nil, now: Date = Date(),
    ) -> Bool {
        // Silence is the measure: a transcript that ends mid-turn may still be a stopped process.
        // A goal whose checks Claude capped waits for the user; a nudge would only restart the rounds.
        // A turn that handed a question or decision to the user waits for them; a nudge answered it
        // for them once and started unrequested work (shopifyplaylistenhancer, 28.09.).
        guard transcript.hasActiveGoal || transcript.isGoalPaused, !transcript.isUsageLimited,
              !transcript.isGoalCheckCapped, transcript.turnEndRequest == nil,
              let modified = transcript.modifiedAt
        else { return false }
        // A session idle before a restart stays idle until it works again (ConversationCopilot,
        // 14 nudges after restarts on 29.09.).
        if let restoredAt, !worked(transcript, since: restoredAt) {
            return false
        }
        let silence = transcript.endedWithoutWork || transcript.isGoalPaused ? afterFailure : afterSilence
        return now.timeIntervalSince(modified) >= silence
            && now.timeIntervalSince(lastNudge[conversation] ?? .distantPast)
            >= wait(before: conversation, transcript: transcript)
    }

    /// Work after `date`: a message, or a reply of Claude's own (a goal-hook or cron turn).
    /// Cron prompts alone, synthetic replies and background notices are none.
    static func worked(_ transcript: ClaudeTranscript, since date: Date) -> Bool {
        (transcript.lastWorkAt ?? .distantPast) > date
            || transcript.messages.contains { $0.role == .user && ($0.date ?? .distantPast) > date }
    }

    /// Lifts the restore gate for good once the session worked again, or this run set its goal
    /// again with `/goal`; the message that showed it leaves the read tail after about an hour.
    static func release(_ conversation: UUID, transcript: ClaudeTranscript, goalSent: Bool) {
        guard let restored = restoredAt[conversation], goalSent || worked(transcript, since: restored) else { return }
        restoredAt[conversation] = nil
    }
}

extension CockpitClaudeWatchdog {
    /// The spacing doubles with each nudge the session answered only briefly (30, 60, 120 … min):
    /// it keeps reporting the same blocker. A message of the user's, another goal or half an hour
    /// of work after the last nudge starts over.
    static func wait(before conversation: UUID, transcript: ClaudeTranscript) -> TimeInterval {
        guard let last = lastNudge[conversation], !movedOn(transcript, conversation: conversation, since: last)
        else { return spacing }
        return spacing * pow(2, Double(min(unanswered[conversation] ?? 0, 4)))
    }

    static func noteNudge(_ transcript: ClaudeTranscript, conversation: UUID, now: Date = Date()) {
        let answered = lastNudge[conversation].map { movedOn(transcript, conversation: conversation, since: $0) }
        unanswered[conversation] = answered == false ? (unanswered[conversation] ?? 0) + 1 : 0
        nudgedGoal[conversation] = transcript.goalCondition ?? nudgedGoal[conversation]
        lastNudge[conversation] = now
    }

    private static func movedOn(_ transcript: ClaudeTranscript, conversation: UUID, since nudge: Date) -> Bool {
        let wrote = transcript.messages.contains {
            $0.role == .user && !$0.text.contains(message) && ($0.date ?? .distantPast) > nudge
        }
        let otherGoal = transcript.goalCondition.map { $0 != nudgedGoal[conversation] ?? $0 } ?? false
        return wrote || otherGoal || (transcript.lastWorkAt ?? .distantPast).timeIntervalSince(nudge) >= spacing
    }
}

extension CockpitClaudeWatchdog {
    /// No turn on screen; a tile out of view may show no text at all, then silence decides.
    static func looksIdle(_ screen: String) -> Bool {
        guard !screen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        return !screen.localizedCaseInsensitiveContains("esc to interrupt") && !ClaudeTrustPrompt.isAwaiting(screen)
    }
}

extension CockpitRootView {
    /// Runs once a minute; silence is measured in minutes anyway.
    func nudgeStalledClaudeGoals() async {
        guard Date().timeIntervalSince(CockpitClaudeWatchdog.lastRun) >= 60 else { return }
        CockpitClaudeWatchdog.lastRun = Date()
        for session in workspaceSessions where session.isClaudeSession {
            guard let conversation = session.threadID.flatMap(UUID.init(uuidString:)),
                  CockpitClaudeFirstMessages.all()[session.id.rawValue.uuidString] == nil,
                  let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning
            else { continue }
            let directory = URL(fileURLWithPath: session.path)
            let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
            // The first look reads the whole conversation to find where its goal was set.
            let tail = CockpitClaudeWatchdog.knownGoal[conversation] == nil ? 64_000_000 : 400_000
            var transcript = await Task.detached(priority: .utility) {
                ClaudeTranscript.read(
                    sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                    tailBytes: tail,
                )
            }.value
            if let read = transcript {
                if read.hasGoalNotice || tail > 400_000 {
                    CockpitClaudeWatchdog.knownGoal[conversation] = read.hasActiveGoal
                }
                transcript?.hasActiveGoal = CockpitClaudeWatchdog.knownGoal[conversation] ?? false
            }
            guard let transcript else { continue }
            // Also a goal the Cockpit paused for its loop: its card offered only "Ziel fortsetzen".
            endSelfRequestedGoal(session, conversation: conversation, transcript: transcript)
            endReportedGoal(session, conversation: conversation, transcript: transcript)
            guard CockpitClaudeGoalWaits.wait(for: session.id) == nil, claudeMayType(session.id) else { continue }
            CockpitClaudeWatchdog.release(
                conversation, transcript: transcript, goalSent: CockpitClaudeGoals.commandSent.contains(conversation),
            )
            // A paused goal the Cockpit set itself resumes through its own driver.
            guard !(transcript.isGoalPaused && CockpitClaudeGoals.goal(for: session.id) != nil),
                  CockpitClaudeWatchdog.needsNudge(
                      transcript, conversation: conversation,
                      restoredAt: CockpitClaudeWatchdog.restoredAt[conversation],
                  ),
                  CockpitClaudeWatchdog.looksIdle(lifecycle.currentViewportText),
                  !nudgeIsHeld(session)
            else { continue }
            CockpitClaudeWatchdog.noteNudge(transcript, conversation: conversation)
            nudge(session)
        }
    }

    /// Held work is not nudged: the next minute's run looks again, and the gap starts only once a
    /// nudge went out. STOP is refused by the send itself.
    private func nudgeIsHeld(_ session: WorkspaceSession) -> Bool {
        Self.claudeContinuationHold(
            permitCurrent: true, boundToAccount: true,
            reserve: CockpitAccountWorkReserve.shared.blocked[session.accountID],
            scopeStopped: scopeStopped(session),
        ) != .go
    }

    /// The Cockpit's own nudge, never passing for the user's words (ADR 0027).
    private func nudge(_ session: WorkspaceSession) {
        CockpitOrchestrationLog.logger.notice("nudging stalled goal in \(session.project, privacy: .public)")
        CockpitQuestionLoop.runDetached(Self.claudeTypingSlot(session.id)) {
            try? await sendCockpitNotice(CockpitClaudeWatchdog.message, to: session.id)
        }
    }
}
