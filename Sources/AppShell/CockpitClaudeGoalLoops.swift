import AutomationDomain
import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// Decides from a transcript whether a goal session only waits and should hand its goal back.
enum CockpitClaudeGoalLoops {
    /// A loop found in a transcript older than this is history, not the current state.
    static let freshness: TimeInterval = 3 * 60
    @MainActor static var watch = CockpitClaudeGoalRoundWatch()

    /// The wait to record, or `nil` while the session works or its loop lies in the past; a
    /// restart rewrites the transcript, so the latest round decides, not the file's age. A goal
    /// Claude capped itself after such rounds still counts: it waits for a message.
    static func wait(in transcript: ClaudeTranscript, storedGoal: String?, now: Date = Date()) -> ClaudeGoalWait? {
        guard let loop = transcript.goalLoop, now.timeIntervalSince(loop.lastRound) < freshness,
              let goal = transcript.goalCondition ?? storedGoal, !goal.isEmpty
        else { return nil }
        return .init(goal: goal, waitingFor: loop.lastReply, since: now)
    }

    /// The recorded wait is over once someone wrote to the session after it began: E5C22F38 waited
    /// from 29.09 23:41 on through two messages the user typed in the terminal, and its card,
    /// banner and iPhone entry stayed. So is it once Claude found the goal met, or when a goal runs
    /// again without looping some minutes after the pause (set anew by the user in the terminal).
    static func isResumedElsewhere(_ transcript: ClaudeTranscript, wait: ClaudeGoalWait, now: Date = Date()) -> Bool {
        // A message during a manual pause must not re-enable the goal driver.
        if wait.isManual {
            return false
        }
        if hasTurn(in: transcript, after: wait.since) {
            return true
        }
        if !transcript.hasActiveGoal, let achieved = transcript.achievedGoal, sameGoal(achieved, wait.goal) {
            return true
        }
        return now.timeIntervalSince(wait.since) > freshness && transcript.hasActiveGoal
            && transcript.goalLoop == nil && !transcript.isGoalCheckCapped
    }

    /// A message to the session after `date`, or a turn Claude finished since without a goal loop: the
    /// Escape that ends the waiting turn writes "[Request interrupted by user]", and the Cockpit's
    /// `/goal clear` is a command record. A Cockpit note reaches Claude as a meta record, so only its
    /// reply showed the session going on; the card "Ziel fortsetzen" stayed after it (Rechnungs-Automation,
    /// 13.10.2026 11:13). The looping turn the pause interrupts may still end just after it.
    /// The brake's own notice (`CockpitParkedGoals.noticeMarker`) and the reply that ends its turn are no one
    /// else's turn (TC#305).
    static func hasTurn(in transcript: ClaudeTranscript, after date: Date) -> Bool {
        var notice: Date?
        for message in transcript.messages {
            guard let sent = message.date, sent > date else { continue }
            if message.role == .assistant {
                if let at = notice, sent.timeIntervalSince(at) <= CockpitParkedGoals.noticeReply {
                    notice = message.endsTurn ? nil : at
                } else if message.endsTurn, message.text != "No response requested.", transcript.goalLoop == nil,
                          sent.timeIntervalSince(date) > pauseSettle {
                    return true
                }
            } else if CockpitParkedGoals.isNotice(message.text) {
                notice = sent
            } else if !message.text.hasPrefix("[Request interrupted") {
                return true
            }
        }
        return false
    }

    /// Escape, `/goal clear` and the end of the interrupted turn take a few seconds after the pause.
    static let pauseSettle: TimeInterval = 60

    private static func sameGoal(_ lhs: String, _ rhs: String) -> Bool {
        let key = { (text: String) in String(text.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(80)) }
        return !key(rhs).isEmpty && key(lhs) == key(rhs)
    }
}

/// The user told a goal session to stop ("Stoppen, bis ich manuell fortsetze", BetterIPTV 16.11.2026),
/// yet its goal check and the Cockpit's nudges kept starting turns that asked the same again. The
/// session ends its own goal (role rule); when it has not five minutes after the stop and answered it, the
/// Cockpit ends it for the user, as `cockpit_session_goal` clear would.
enum CockpitUserGoalStop {
    static let grace: TimeInterval = 5 * 60
    /// Stops already acted on, by conversation and the stop's time: one end per stop.
    @MainActor static var handled = Set<String>()

    /// A short message that is a stop and nothing else: "stopp", "wir hören hier auf", "Ziel beenden",
    /// "erstmal stoppen bzw. Aufgabe beenden"; a banner reply keeps its quote ("Zu „…“: stopp").
    static func isStop(_ text: String) -> Bool {
        var line = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if line.hasPrefix("zu „"), let quote = line.range(of: "“:") {
            line = String(line[quote.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        guard line.count <= 80 else { return false }
        // The whole message: "Lass es laufen", "Stopp den Build und starte neu" go on.
        let lead = #"^(ok(ay)?,? |bitte |erstmal |dann |nein,? )?"#
        let stop = #"(stopp?(en)?|abbrechen|brich ab|hör (jetzt |hier )?auf|aufhören|schluss( jetzt)?|"#
            + #"wir (hören|stoppen|machen) hier (auf|schluss)|wir stoppen( hier)?|lass (es|das) sein|"#
            + #"(ziel|goal|task|aufgabe) (beenden|löschen|abbrechen)|beende (das |dein )?(ziel|goal|task|aufgabe))"#
        let tail = #"([,;]? (bitte|jetzt|hier|bis ich .*|bzw\. .*))?[.! ]*$"#
        return line.range(of: lead + stop + tail, options: .regularExpression) != nil
    }

    /// When the user's last message, a stop, was answered and the goal set before it still runs `grace`
    /// later; nil otherwise. A goal set after the stop is a new decision of the user's.
    static func unheededStop(in transcript: ClaudeTranscript, now: Date = Date()) -> Date? {
        guard transcript.hasActiveGoal,
              let stop = transcript.messages.last(where: { $0.role == .user && isUserText($0.text) }),
              let at = stop.date, isStop(stop.text), now.timeIntervalSince(at) >= grace,
              (transcript.goalSetAt ?? .distantPast) < at,
              transcript.messages.contains(where: { $0.role == .assistant && $0.endsTurn && ($0.date ?? at) > at }),
              // A choice answered after the stop ("weiter?" – "ja") is the user's newer word.
              (transcript.dialogAnsweredAt ?? .distantPast) < at
        else { return nil }
        return at
    }

    /// The user's own words: not the Cockpit's or the orchestrator's marked messages, commands or notices.
    private static func isUserText(_ text: String) -> Bool {
        !text.hasPrefix("[") && !text.hasPrefix("<") && !text.hasPrefix("Stop hook")
    }
}

extension CockpitRootView {
    /// The Cockpit ends the goal the user stopped (`CockpitUserGoalStop`); true when it acted on this read.
    func endUnheededUserStop(_ session: WorkspaceSession, conversation: UUID, transcript: ClaudeTranscript) -> Bool {
        guard let stop = CockpitUserGoalStop.unheededStop(in: transcript),
              case let key = conversation.uuidString + "@\(stop.timeIntervalSince1970)",
              CockpitUserGoalStop.handled.insert(key).inserted
        else { return false }
        CockpitOrchestrationLog.logger.notice(
            "goal kept running after the user's stop in \(session.project, privacy: .public)",
        )
        Task {
            do {
                _ = try await endSessionGoal(
                    session, reason: String(localized: "Nutzer hat gestoppt", bundle: .main), interruptsTurn: true,
                )
            } catch {
                // Not confirmed: the next sweep tries this stop again.
                CockpitUserGoalStop.handled.remove(key)
                CockpitOrchestrationLog.logger.error(
                    "goal after the user's stop not ended: \(error, privacy: .public)",
                )
            }
        }
        return true
    }

    /// With the delivery pass, every tile once a minute and in between a tile after a new goal-check round
    /// (`CockpitClaudeGoalRoundWatch`): a goal session that only waits gets its goal cleared (and
    /// remembered); the user hears about it once, the coordinator reads it as waiting for the user.
    func pauseLoopingClaudeGoals() async {
        let sweep = CockpitClaudeGoalLoops.watch.startPass()
        // Read once per pass, and only with a Claude tile: the waits a goal may park on (TC#305).
        let openWaits = workspaceSessions.contains(where: \.isClaudeSession) ? await openWaitConditionsForParking() : []
        for session in workspaceSessions where session.isClaudeSession {
            guard let conversation = session.threadID.flatMap(UUID.init(uuidString:)),
                  let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning,
                  !claudeDialogIsOpen(session.id), !claudeTypingIsBusy(session.id),
                  let transcript = await goalLoopTranscript(session, conversation: conversation, sweep: sweep),
                  !questionCenter.isDelivering(to: session.id),
                  // A user's stop is ended with the sweep, as before: a failed end retries a minute later.
                  sweep || CockpitUserGoalStop.unheededStop(in: transcript) == nil,
                  !endUnheededUserStop(session, conversation: conversation, transcript: transcript),
                  !endHeldGoalClear(session, transcript: transcript) else { continue }
            // An in-flight answer may itself have resumed the Goal. Its wait stays until delivery.
            if var wait = CockpitClaudeGoalWaits.wait(for: session.id) {
                guard wait.matches(session) else { continue }
                if wait.parkedOn != nil, !wait.isManual {
                    await settleParkedGoal(wait, session: session, transcript: transcript)
                    continue
                }
                noteScheduledWake(&wait, session: session)
                await settleOrClearPausedGoal(wait, session: session, transcript: transcript)
                continue
            }
            // A goal its Stop hook cannot find met any more is one too, whatever the rounds say (TC#52); one
            // waiting on a named condition parks before the loop rules see it (TC#305).
            let unfulfillable = await unfulfillableGoalWait(session, transcript: transcript)
            guard var wait = unfulfillable ?? parkedGoalWait(session, transcript: transcript, openWaits: openWaits)
                ?? CockpitClaudeGoalLoops.wait(in: transcript, storedGoal: CockpitClaudeGoals.goal(for: session.id))
            else { continue }
            wait.scheduledWake = scheduledWake(for: session)
            // A choice dialog may have opened during the read; an Escape would decline it.
            guard !claudeDialogIsOpen(session.id) else { continue }
            await takeLoopingGoal(wait, session: session, transcript: transcript)
        }
    }

    /// Marked Escape fallback (SIGINT exits Claude 2.1.337); a single Escape opens no menu.
    func sendGoalLoopEscapeFallback(to sessionID: SessionID, transcript: ClaudeTranscript) async {
        guard let lifecycle = runtimeStore.runtime(for: sessionID)?.lifecycle, !transcript.isGoalCheckCapped,
              !ClaudeDialogGuard.isOpen(sessionID, screen: lifecycle.liveScreenText) else { return }
        try? lifecycle.send(Data("\u{1b}".utf8))
        try? await Task.sleep(for: .milliseconds(1500))
    }

    /// A wait on the orchestrator or another session gets no card: the coordinator takes it up now,
    /// the stalled-goal escalation after that.
    func handAgentGoalWaitToCoordinator(_ wait: ClaudeGoalWait, session: WorkspaceSession) async {
        guard wait.waitsOnAgent else { return }
        let taken = await orchestration?.assessQuestionNow(sessionID: session.id) ?? false
        CockpitOrchestrationLog.logger.notice(
            "goal wait on an agent in \(session.project, privacy: .public) to the coordinator: \(taken)",
        )
    }

    /// The user answered a paused goal: the goal is set again first (its command runs only at an
    /// idle prompt), then the answer follows as a message.
    func resumeClaudeGoal(_ sessionID: SessionID, answer: String) async {
        guard let wait = CockpitClaudeGoalWaits.wait(for: sessionID),
              let session = workspaceSessions.first(where: { $0.id == sessionID && $0.isClaudeSession })
        else { return }
        do {
            try await resumeBoundClaudeGoal(wait, in: session)
        } catch {
            CockpitOrchestrationLog.logger.error("paused goal not set again: \(error, privacy: .public)")
            showSessionError(error)
            return
        }
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != CockpitClaudeGoalWaits.resumeAnswer else { return }
        let fallback: (text: String, reason: String)
        if text.hasPrefix("[Cockpit] ") {
            let deadline = Date().addingTimeInterval(30)
            if await relayWhenPossible(text, sender: .cockpit, to: session, deadline: deadline) != .unavailable {
                return
            }
            fallback = (SessionInputSender.cockpit.typed(text, claude: true), "Claude-Sitzungskanal nicht verfügbar")
        } else {
            switch await relayUserAnswer(text, to: sessionID, stillWanted: nil) {
            case .sent: return
            case .undelivered: showSessionError(SessionInputUndelivered()); return
            case .typed: fallback = (text, "Claude-Nutzerkanal nicht verfügbar")
            }
        }
        ClaudeGoalChannel.logFallback(action: "goal_resume_reply", session: session, reason: fallback.reason)
        try? await Self.typeIntoClaude(fallback.text, sessionID: sessionID, store: runtimeStore)
    }

    /// One question per paused goal, as long as its session runs.
    var goalWaitQuestions: [CockpitQuestion] {
        let waits = CockpitClaudeGoalWaits.all()
        return workspaceSessions.compactMap { session in
            guard session.isClaudeSession, let wait = waits[session.id.rawValue.uuidString],
                  !wait.isManual, wait.matches(session),
                  // A wait on the orchestrator or another session is theirs to resolve, not the user's;
                  // one on an active schedule ends with its wake.
                  !wait.waitsOnAgent,
                  !(wait.waitsOnSchedule() && (!schedulesKnown || scheduledWake(for: session) != nil)),
                  // Once its run is claimed the wake is due: a question now would hold that run.
                  !(wait.yieldsToSchedule && scheduledRunPending(for: session)),
                  runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
            else { return nil }
            return .init(
                sessionID: session.id, project: session.project,
                question: CockpitClaudeGoalWaits.question(for: wait), route: .goalWait,
            )
        }
    }

    /// A recorded wait follows its schedule: a new, moved, paused or archived plan changes it.
    private func noteScheduledWake(_ wait: inout ClaudeGoalWait, session: WorkspaceSession) {
        // Before the scheduler's first read its empty list is no evidence; the stored wake stays.
        guard schedulesKnown else { return }
        let wake = wait.isManual ? nil : scheduledWake(for: session)
        guard wait.scheduledWake != wake else { return }
        wait.scheduledWake = wake
        CockpitClaudeGoalWaits.set(wait, for: session.id)
    }

    private var schedulesKnown: Bool {
        automation?.scheduling.hasLoadedActions == true
    }

    /// The earliest upcoming run of an active schedule bound to this session's current account,
    /// thread and project; a plan for an earlier binding cannot wake it.
    func scheduledWake(for session: WorkspaceSession, now: Date = Date()) -> Date? {
        automation?.scheduling.actions.compactMap { action in
            Self.scheduledWake(of: action, session: session, now: now)
        }.min()
    }

    nonisolated static func scheduledWake(of action: ScheduledAction, session: WorkspaceSession, now: Date) -> Date? {
        guard action.status == .active, binds(action, to: session), let next = action.nextRunAt, next > now
        else { return nil }
        return next
    }

    /// A claimed run bound to this session that is not yet sent: the wake its goal wait was kept for.
    /// Only before delivery: an unknown or unverified delivery must not hide the question for good.
    func scheduledRunPending(for session: WorkspaceSession) -> Bool {
        automation?.scheduling.runs.contains {
            [.claimed, .waiting].contains($0.status) && Self.binds($0.actionSnapshot, to: session)
        } == true
    }
}
