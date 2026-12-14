import AutomationDomain
import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

/// A goal session that waits for a named condition is parked, not left to the Stop hook and not handed to
/// the user (TC#305): the adpilot worker 407D896F answered "Ich warte weiter auf die Freigabe des Leads" seven
/// times in 26 s, the loop brake cleared its goal as a wait on the user, and the worker read the cleared goal
/// as the user's decision. A named condition is an open `cockpit_wait_for` of the session (after the Stop hook
/// drove it once more) or a worker's own words waiting on its lead (two rounds without tools). The parked goal
/// is kept and set again once a note, a wake-up or another message reaches the session, its wait settles, or a
/// park on the lead outlasts the longest `cockpit_wait_for`; no user card, no coordinator question.
enum CockpitParkedGoals {
    /// `parkedOn` of a worker waiting on a note from its lead; otherwise the `cockpit_wait_for` ID.
    static let leadTarget = "lead"
    /// Answered rounds in a row, without a tool call, that wait on the lead before the goal parks.
    static let leadRounds = 2
    /// A park on the lead with no note this long resumes, as the longest `cockpit_wait_for` would wake.
    static let leadParkLimit = TimeInterval(WaitCondition.maximumTimeoutMinutes) * 60
    /// The opening of every notice the brake types into the session; it is not a turn of anyone else.
    static let noticeMarker = "[Cockpit – nicht vom Nutzer] Schleifenbremse"
    /// A reply ending its turn this soon after the notice answers it.
    static let noticeReply: TimeInterval = 5 * 60

    /// The latest note or wake-up that reached each session, parked or not: one just before the pause ends
    /// the park that read the transcript without it.
    @MainActor static var events: [SessionID: Date] = [:]
    /// Pauses between storing the wait and typing the notice: a resume now would find the goal not yet cleared.
    @MainActor static var parking: Set<SessionID> = []
    /// Resumes in flight: the note hook and the sweep must not set the goal twice.
    @MainActor static var resuming: Set<SessionID> = []
    /// The goal each worker's lead last heard about: once per goal, so a lead's "warte weiter" and the next
    /// park do not trade notes without end.
    @MainActor static var leadTold: [SessionID: String] = [:]

    /// What the goal parks on, or nil. Only while the latest round, open or answered, is fresh and calls no
    /// tool: the latest open wait the Stop hook drove the session past, else the lead its replies wait on.
    static func parkTarget(
        _ transcript: ClaudeTranscript, openWaits: [WaitCondition], hasLead: Bool, now: Date = Date(),
    ) -> String? {
        guard transcript.hasActiveGoal, !transcript.isGoalPaused, let current = transcript.goalRounds.last,
              current.tools == 0, now.timeIntervalSince(current.start) < CockpitClaudeGoalLoops.freshness
        else { return nil }
        let answered = transcript.goalRounds.filter { !$0.reply.isEmpty }
        // A worker that works on other parts beside its wait calls tools and keeps its goal.
        if let latest = answered.last, latest.tools == 0,
           let wait = openWaits.filter({ $0.createdAt < latest.start }).max(by: { $0.createdAt < $1.createdAt }) {
            return wait.id
        }
        let recent = answered.suffix(leadRounds)
        guard hasLead, recent.count == leadRounds,
              recent.allSatisfy({ $0.tools == 0 && waitsOnLead($0.reply) }) else { return nil }
        return leadTarget
    }

    /// One clause waits on the lead and the reply neither asks nor addresses the user: "Ich warte weiter auf
    /// die Freigabe des Leads" does; "Ich warte auf den Build, danach Report an den Lead", "Soll ich auf den Lead
    /// warten?" or "… dich oder den Lead" do not.
    static func waitsOnLead(_ text: String) -> Bool {
        let lower = text.lowercased()
        let words = { (part: Substring) in Set(part.split { !$0.isLetter }.map(String.init)) }
        let user: Set = [
            "du", "dich", "dir", "dein", "deine", "deinen", "deiner", "deinem", "sie", "ihnen", "euch", "nutzer",
            "nutzers", "nutzerin", "user", "users", "you", "your",
        ]
        guard !lower.contains("?"), words(lower[...]).isDisjoint(with: user) else { return false }
        return lower.split { ".,;:!\n–—".contains($0) }.contains { clause in
            let clauseWords = words(clause)
            return clauseWords.contains { $0.hasPrefix("wart") || $0.hasPrefix("wait") }
                && !clauseWords.isDisjoint(with: ["lead", "leads"])
        }
    }

    /// The parked goal resumes: a note or wake-up came after its pause (`event`), another message got a turn
    /// (`answered`), the wait it parks on is settled (`settled`, false while unreadable), or a park on the lead
    /// outlasted `leadParkLimit`.
    static func resumes(
        _ wait: ClaudeGoalWait, event: Date?, answered: Bool, settled: Bool, now: Date = Date(),
    ) -> Bool {
        guard let target = wait.parkedOn, !wait.isManual else { return false }
        if answered || (event ?? .distantPast) > wait.since {
            return true
        }
        return target == leadTarget ? now.timeIntervalSince(wait.since) > leadParkLimit : settled
    }

    static func isNotice(_ text: String) -> Bool {
        text.hasPrefix(noticeMarker)
    }

    /// What the brake tells the session: it, not the user, took the goal, and what happens next.
    static func notice(for wait: ClaudeGoalWait) -> String {
        let goal = "„\(wait.goal.prefix(160))“"
        guard let target = wait.parkedOn else {
            return noticeMarker + ": Das Cockpit hat dein Ziel \(goal) pausiert, weil die Stop-Hook-Runden "
                + "unverändert blieben – nicht der Nutzer. Das Ziel ist gespeichert; wer es fortsetzt, ist schon "
                + "informiert. Stelle dazu keine Rückfrage an den Nutzer und beende diesen Turn."
        }
        let event = target == leadTarget
            ? "die nächste Notiz deines Leads eintrifft"
            : "deine Wartebedingung \(target) (cockpit_wait_for) erfüllt ist oder abläuft"
        return noticeMarker + ": Das Cockpit hat dein Ziel \(goal) geparkt, solange du wartest – nicht der "
            + "Nutzer. Es ist gespeichert und wird automatisch wieder gesetzt, sobald \(event). Stelle dazu "
            + "keine Rückfrage an den Nutzer und beende diesen Turn."
    }
}

extension CockpitRootView {
    /// The open `cockpit_wait_for` records of all sessions, read once per brake pass (empty when unreadable:
    /// nothing parks on a wait then, the brake keeps its rules).
    func openWaitConditionsForParking() async -> [WaitCondition] {
        let inbox = DelegationInbox.standard
        return await Task.detached(priority: .utility) { inbox.openWaitConditions() }.value
    }

    /// The brake takes the goal it decided to pause: stores the wait, ends the waiting turn, types `/goal clear`
    /// and its notice (TC#305: the brake, not the user), then asks once; a parked goal only tells its lead.
    func takeLoopingGoal(_ wait: ClaudeGoalWait, session: WorkspaceSession, transcript: ClaudeTranscript) async {
        // No resume until its clear and notice are typed; no await lies between the park's check and here.
        let parks = wait.parkedOn != nil
        if parks {
            CockpitParkedGoals.parking.insert(session.id)
        }
        CockpitClaudeGoalWaits.set(wait, for: session.id)
        // The Cockpit's own goal driver must not set the goal again behind the user's back.
        CockpitClaudeGoals.set(nil, for: session.id)
        CockpitOrchestrationLog.logger.notice("goal loop paused in \(session.project, privacy: .public)")
        switch await relaunchClaudeWithGoalCommand(
            "/goal clear", in: session, allowsInterrupt: !transcript.isGoalCheckCapped, transcript: transcript,
        ) {
        case .relaunched:
            refreshGoalWaitAfterClearRelaunch(wait, session: session)
            await deliverBrakeNotice(wait, to: session)
        case .blocked: break
        case let .fallback(reason):
            ClaudeGoalChannel.logFallback(action: "goal_loop_pause", session: session, reason: reason)
            await sendGoalLoopEscapeFallback(to: session.id, transcript: transcript)
            if await typeGoalClearWhenSlotFree(session.id, tryRelaunch: false) {
                await deliverBrakeNotice(wait, to: session)
            }
        }
        if parks {
            CockpitParkedGoals.parking.remove(session.id)
            tellLeadAboutParkedGoal(wait, session: session)
        } else {
            await askAboutPausedGoal(wait, session: session)
        }
    }

    /// The pause of a goal waiting on a named condition (`CockpitParkedGoals.parkTarget`), or nil; none once a
    /// note or message reached the session after the latest round the transcript shows.
    func parkedGoalWait(
        _ session: WorkspaceSession, transcript: ClaudeTranscript, openWaits: [WaitCondition],
    ) -> ClaudeGoalWait? {
        let tile = session.id.rawValue.uuidString.lowercased()
        let own = openWaits.filter { $0.waiterSessionID == tile }
        let hasLead = CockpitWorkerLinks.shared.links[session.id].map { link in
            workspaceSessions.contains { $0.id == link.parent }
        } ?? false
        guard let round = transcript.goalRounds.last?.start,
              ([CockpitParkedGoals.events[session.id], transcript.goalInputAt].compactMap(\.self).max()
                  ?? .distantPast) <= round,
              let target = CockpitParkedGoals.parkTarget(transcript, openWaits: own, hasLead: hasLead),
              let goal = transcript.goalCondition ?? CockpitClaudeGoals.goal(for: session.id), !goal.isEmpty
        else { return nil }
        let reply = transcript.goalRounds.last { !$0.reply.isEmpty }?.reply ?? ""
        let waitingFor = target == CockpitParkedGoals.leadTarget
            ? "Wartet auf eine Notiz des Leads: \(reply.prefix(300))"
            : "Wartet auf cockpit_wait_for \(target)."
        return .init(goal: goal, waitingFor: waitingFor, since: Date(), parkedOn: target)
    }

    /// A stored parked wait: its clear is retried as for any pause; someone setting a goal or the user typing
    /// ends it; an event (`CockpitParkedGoals.resumes`) sets the goal again once the session's turn is over.
    func settleParkedGoal(_ wait: ClaudeGoalWait, session: WorkspaceSession, transcript: ClaudeTranscript) async {
        guard !CockpitParkedGoals.parking.contains(session.id), !CockpitParkedGoals.resuming.contains(session.id)
        else { return }
        let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
        let check = CockpitPausedGoalClears.check(transcript, wait: wait, userTypedAt: lifecycle?.lastUserKeystroke)
        guard check == .settle else {
            return await settleOrClearPausedGoal(wait, session: session, transcript: transcript)
        }
        if transcript.hasActiveGoal || (lifecycle?.lastUserKeystroke ?? .distantPast) > wait.since {
            CockpitClaudeGoalWaits.set(nil, for: session.id)
            CockpitOrchestrationLog.logger.notice("parked goal taken over in \(session.project, privacy: .public)")
            return
        }
        let settled = await parkedWaitSettled(wait)
        guard !transcript.isWorking, CockpitParkedGoals.resumes(
            wait, event: CockpitParkedGoals.events[session.id],
            answered: CockpitClaudeGoalLoops.hasTurn(in: transcript, after: wait.since), settled: settled,
        ) else { return }
        await resumeParkedGoal(session.id)
    }

    /// The `cockpit_wait_for` a goal parks on has an outcome; an unreadable or missing record has none.
    private func parkedWaitSettled(_ wait: ClaudeGoalWait) async -> Bool {
        guard let id = wait.parkedOn, id != CockpitParkedGoals.leadTarget else { return false }
        let inbox = DelegationInbox.standard
        return await Task.detached(priority: .utility) { inbox.waitCondition(id: id)?.outcome != nil }.value
    }

    /// A note or wake-up reached `sessionID` (a full tile ID, any case): remembered for every session, and a
    /// parked goal there resumes, at once when the session takes it within the goal's input deadline, else with
    /// the next brake pass.
    func noteParkedGoalEvent(_ sessionID: String) async {
        guard let id = UUID(uuidString: sessionID).map(SessionID.init(rawValue:)) else { return }
        CockpitParkedGoals.events[id] = Date()
        await resumeParkedGoal(id)
    }

    /// Sets the parked goal again once its clear took; a refusal (busy turn, STOP, a goal set meanwhile) leaves
    /// it to the next pass.
    func resumeParkedGoal(_ id: SessionID) async {
        guard let wait = CockpitClaudeGoalWaits.wait(for: id), wait.parkedOn != nil, !wait.isManual,
              !CockpitParkedGoals.parking.contains(id),
              let session = workspaceSessions.first(where: { $0.id == id && $0.isClaudeSession }),
              CockpitParkedGoals.resuming.insert(id).inserted else { return }
        defer { CockpitParkedGoals.resuming.remove(id) }
        do {
            // A goal still active is the pause's clear not yet taken: the sweep clears again first.
            guard try await !readClaudeGoalTranscript(session).hasActiveGoal else { return }
            try await resumeBoundClaudeGoal(wait, in: session)
            CockpitOrchestrationLog.logger.notice("parked goal resumed in \(session.project, privacy: .public)")
        } catch {
            CockpitOrchestrationLog.logger.notice(
                "parked goal not resumed yet in \(session.project, privacy: .public): \(error, privacy: .public)",
            )
        }
    }

    /// Delivers the brake's notice over Claude's session channel after `/goal clear` (ADR 0027).
    func deliverBrakeNotice(_ wait: ClaudeGoalWait, to session: WorkspaceSession) async {
        let text = CockpitParkedGoals.notice(for: wait)
        let deadline = Date().addingTimeInterval(30)
        if await relayWhenPossible(text, sender: .cockpit, to: session, deadline: deadline) == .unavailable {
            CockpitOrchestrationLog.logger.notice(
                "brake notice skipped in \(session.project, privacy: .public): session channel unavailable",
            )
        }
    }

    /// A worker parked on its lead: the lead hears once that its note resumes the worker's goal, so neither
    /// waits on the other unseen.
    func tellLeadAboutParkedGoal(_ wait: ClaudeGoalWait, session: WorkspaceSession) {
        guard wait.parkedOn == CockpitParkedGoals.leadTarget, CockpitParkedGoals.leadTold[session.id] != wait.goal,
              let lead = CockpitWorkerLinks.shared.links[session.id]?.parent,
              workspaceSessions.contains(where: { $0.id == lead }) else { return }
        CockpitParkedGoals.leadTold[session.id] = wait.goal
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        CockpitWorkerLinks.shared.queue(
            "Cockpit: \(label) wartet auf deine Notiz; sein Ziel ist geparkt und läuft mit deiner nächsten "
                + "Notiz (cockpit_note) weiter. Keine Nutzerfrage.",
            for: lead, sender: .cockpit,
        )
    }

    nonisolated static func binds(_ action: ScheduledAction, to session: WorkspaceSession) -> Bool {
        let target: ScheduledSessionTarget? = if case let .session(bound) = action.target {
            bound
        } else {
            action.sessionContext?.target
        }
        guard let target else { return false }
        return target.sessionID == session.id && target.accountID == session.accountID
            && target.threadID == session.threadID && target.projectID == session.projectID
    }
}
