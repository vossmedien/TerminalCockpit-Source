import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

/// A Claude goal whose Stop hook can no longer find it met, whatever the session does (TC#52). On 18.11.2026
/// worker bb0f14be lost its Cockpit tools and ran 307 goal rounds; E2B22F, 3BE7E3 and 1A72B1 kept a goal
/// after their delegation was reported, so every round asked for a report `cockpit_report` refuses. Their
/// replies varied in wording and called tools, so the transcript loop rules (`ClaudeGoalLoop`) missed them.
/// These two causes need no wording: a few rounds after the report or the loss pause the goal like a loop
/// (`pauseLoopingClaudeGoals`), and exactly one question goes to the worker's lead, else to the user.
enum CockpitUnfulfillableGoals {
    /// Rounds after the report: the first may still be the reporting turn's own check.
    static let reportedRounds = 2
    /// Rounds after a message that came after the report, none of them working (at most `idleTools` tool calls):
    /// the message was no new work. adpilot 34530F7E took each lead note, nudge and broadcast as one and ran 63
    /// rounds of "Unverändert: Ich warte auf den Lead" (TC#190, 01.12.2026); n = 3 as the user asked (TC#52).
    static let reportedRoundsAfterInput = 3
    static let idleTools = 2
    /// Rounds after the loss: one may still finish local work, a third finds the same wall.
    static let disconnectedRounds = 3
    /// Marks the Cockpit's own pause reason; such a wait asks the lead, not the coordinator.
    static let marker = "[Cockpit] "

    enum Cause: Equatable {
        case reported(delegationID: String)
        case toolsDisconnected(since: Date)
        /// `CockpitUnfulfillableGoals+IdleRounds.swift`.
        case idleRounds(since: Date)

        var logName: String {
            switch self {
            case let .reported(id): "reported \(id)"
            case .toolsDisconnected: "tools disconnected"
            case .idleRounds: "idle rounds"
            }
        }
    }

    /// A delegation of the session that already holds its final report.
    struct ReportedDelegation: Equatable {
        let id: String
        let reportedAt: Date
        let lead: SessionID?
        var accepted = false
        var goal: String?
    }

    /// The cause, or nil while the goal can still be met. Only a running goal whose latest round is fresh.
    /// A message after the report (the user's, a lead's correction, a goal set) may be new work, not the
    /// handed goal: only rounds after it count then, and only idle ones (`reportedRoundsAfterInput`). The
    /// connection history can precede the round window. Lost tools stop a goal only once its rounds keep
    /// naming them.
    static func cause(
        transcript: ClaudeTranscript, reported: ReportedDelegation?, input: Date? = nil, now: Date = Date(),
        freshness: TimeInterval = CockpitClaudeGoalLoops.freshness,
    ) -> Cause? {
        let rounds = transcript.goalRounds
        guard transcript.hasActiveGoal, let last = rounds.last?.start, now.timeIntervalSince(last) < freshness
        else { return nil }
        if let reported, reportHolds(rounds, reported: reported, newerInput: [transcript.goalInputAt, input]) {
            return .reported(delegationID: reported.id)
        }
        // The latest round may still be open: a fast Stop-hook loop starts it right after the reply (TC#52).
        let closed = rounds.last?.reply.isEmpty == true ? rounds.dropLast() : rounds[...]
        if let lost = transcript.cockpitToolsDisconnectedAt,
           case let since = closed.filter({ $0.start >= lost }).suffix(disconnectedRounds),
           since.count == disconnectedRounds, since.allSatisfy({ namesCockpitTools($0.reply) }) {
            return .toolsDisconnected(since: lost)
        }
        let after = [transcript.goalInputAt, input].compactMap(\.self).max()
        return idleSince(closed, open: rounds.last, after: after, transcript: transcript).map { .idleRounds(since: $0) }
    }

    /// Rounds after the report with no message since; after a later message, idle answered rounds after it.
    static func reportHolds(_ rounds: [ClaudeGoalRound], reported: ReportedDelegation, newerInput: [Date?]) -> Bool {
        guard let input = newerInput.compactMap(\.self).max(), input > reported.reportedAt else {
            return rounds.count(where: { $0.start > reported.reportedAt }) >= reportedRounds
        }
        // Only answered rounds: the one still running may yet start the work.
        let since = rounds.filter { $0.start > input && !$0.reply.isEmpty }
        return since.count >= reportedRoundsAfterInput && since.allSatisfy { $0.tools <= idleTools }
    }

    /// The round's reply names the Cockpit's tools or server, i.e. it waits on them.
    static func namesCockpitTools(_ reply: String) -> Bool {
        let lower = reply.lowercased()
        return ["cockpit_", "terminal_cockpit", "terminal-cockpit", "cockpit-mcp", "cockpit-werkzeug"]
            .contains { lower.contains($0) }
    }

    /// What the paused session waits for. A text naming the lead routes the pause to it (`waitsOnAgent`);
    /// without a lead it stays the user's card. No form of address, so it never reads as the user's. Like
    /// the coordinator's notes, these are words for agents and stay in one language: the routing reads them.
    static func waitingFor(_ cause: Cause, hasLead: Bool) -> String {
        switch cause {
        case let .reported(id) where hasLead:
            marker + "Ziel nicht erfüllbar: Delegation \(id) ist schon gemeldet, cockpit_report nimmt keinen "
                + "weiteren Bericht an. Der Lead beendet das Ziel oder vergibt Folgearbeit als neue Delegation."
        case let .reported(id):
            // No agent words: without a lead the user's card asks.
            marker + "Ziel nicht erfüllbar: Der Auftrag \(id) ist schon berichtet, cockpit_report nimmt keinen "
                + "weiteren Bericht an. Das Ziel beenden oder Folgearbeit neu vergeben."
        case .idleRounds:
            // Agent words only: the lead's note is the one question, no user card beside it.
            marker + "Ziel pausiert: \(idleRounds) Stop-Hook-Runden in Folge ohne einen Werkzeugaufruf; die Session "
                + "bringt das Ziel allein nicht weiter. "
                + (hasLead ? "Der Lead setzt das Ziel fort oder beendet es." : "Das Ziel fortsetzen oder beenden.")
        case .toolsDisconnected:
            marker + "Ziel pausiert: Die Cockpit-Werkzeuge (terminal_cockpit) dieser Session sind getrennt; ohne "
                + "diese Verbindung gibt es weder Report noch Einreihen. Das Cockpit verbindet neu. "
                + (hasLead ? "Danach setzt der Lead das Ziel fort." : "Danach das Ziel fortsetzen.")
        }
    }

    /// The one note its lead gets about the paused goal. A reported delegation takes no new goal
    /// (`SessionGoalReportedRefusal`), so only ending it is offered there.
    static func leadNote(label: String, delegationID: String?, waitingFor: String, reported: Bool) -> String {
        let reason = waitingFor.hasPrefix(marker) ? String(waitingFor.dropFirst(marker.count)) : waitingFor
        let subject = delegationID.map { "\(label) (Delegation \($0))" } ?? label
        let way = reported
            ? "Beenden mit cockpit_session_goal (clear) an diese Kachel, Folgearbeit mit cockpit_delegate."
            : "Fortsetzen oder beenden mit cockpit_session_goal an diese Kachel."
        return "[Cockpit] Ziel von \(subject) angehalten: \(reason) \(way)"
    }

    /// Reported delegations by worker session, read at most once a minute off the main actor.
    @MainActor static var receiptCache: (at: Date, bySession: [String: ReportedDelegation]) = (.distantPast, [:])
    static let receiptCacheAge: TimeInterval = 60

    /// A session that still carries an unreported delegation works on it: no report blocks it.
    static func reportedBySession(_ receipts: [ExternalDelegationReceipt]) -> [String: ReportedDelegation] {
        var reported: [String: ReportedDelegation] = [:]
        let open: Set<ExternalDelegationReceipt.State> = [.received, .approved, .started, .forwarded]
        let working = Set(receipts.filter { $0.report == nil && open.contains($0.state) }
            .compactMap { $0.sessionID?.uppercased() })
        for receipt in receipts {
            guard let session = receipt.sessionID?.uppercased(), !working.contains(session),
                  let report = receipt.report else { continue }
            let lead = receipt.requesterSessionID.flatMap(UUID.init(uuidString:)).map(SessionID.init(rawValue:))
            if reported[session].map({ $0.reportedAt < report.reportedAt }) ?? true {
                reported[session] = .init(
                    id: receipt.id, reportedAt: report.reportedAt, lead: lead,
                    accepted: receipt.cost?.leadDecision == "accepted", goal: receipt.goal,
                )
            }
        }
        return reported
    }
}

/// A new goal for a tile whose delegation is already reported can never be met: its Stop hook asks for a
/// report `cockpit_report` refuses as a second one, round after round (E2B22F, 18.11.2026 12:15). It is
/// refused with the way that works instead; ending a goal stays possible.
enum SessionGoalReportedRefusal {
    static let reason = "delegation_reported"

    /// Only Claude's Stop hook turns such a goal into rounds; other runtimes keep their own goal rules.
    static func refuses(
        _ request: CockpitInboxFeature.SessionGoalRequest, reportedDelegation: String?, isClaude: Bool = true,
    ) -> Bool {
        isClaude && request.clear != true && reportedDelegation != nil
    }

    static func line(label: String, delegationID: String) -> String {
        String(
            localized: """
            \(label): Ziel nicht gesetzt – Delegation \(delegationID) ist schon gemeldet, ein weiterer Report wird \
            nicht angenommen. Folgearbeit als neue Delegation (cockpit_delegate) vergeben oder per Notiz klären.
            """,
            bundle: .main,
        )
    }
}

extension CockpitRootView {
    /// The session's delegation with its final report: its worker link, else its receipt.
    func reportedDelegation(for session: WorkspaceSession, now: Date = Date()) async -> CockpitUnfulfillableGoals
        .ReportedDelegation? {
        if let link = CockpitWorkerLinks.shared.links[session.id], link.reported {
            return .init(
                id: link.delegationID, reportedAt: link.reportedAt ?? link.startedAt, lead: link.parent,
                accepted: link.accepted == true, goal: link.handoff?.goal,
            )
        }
        let cache = CockpitUnfulfillableGoals.receiptCache
        if now.timeIntervalSince(cache.at) >= CockpitUnfulfillableGoals.receiptCacheAge {
            let inbox = DelegationInbox.standard
            let receipts = await Task.detached(priority: .utility) { inbox.recentReceipts(limit: .max) }.value
            CockpitUnfulfillableGoals.receiptCache = (now, CockpitUnfulfillableGoals.reportedBySession(receipts))
        }
        return CockpitUnfulfillableGoals.receiptCache.bySession[session.id.rawValue.uuidString.uppercased()]
    }

    /// The pause for a goal its Stop hook cannot find met any more, or nil.
    func unfulfillableGoalWait(_ session: WorkspaceSession, transcript: ClaudeTranscript) async -> ClaudeGoalWait? {
        guard transcript.hasActiveGoal, transcript.goalRounds.count >= CockpitUnfulfillableGoals.reportedRounds,
              let goal = transcript.goalCondition ?? CockpitClaudeGoals.goal(for: session.id), !goal.isEmpty
        else { return nil }
        let reported = await reportedDelegation(for: session)
        let input = [
            ClaudeActivityMonitor.shared.userTurns[session.id], CockpitWorkerLinks.shared.lastInputAt[session.id],
            runtimeStore.runtime(for: session.id)?.lifecycle.lastUserKeystroke,
            orchestration?.coordinatorReached[session.id],
        ].compactMap(\.self).max()
        let hasLead = unfulfillableGoalLead(for: session, reported: reported) != nil
        guard let cause = CockpitUnfulfillableGoals.cause(transcript: transcript, reported: reported, input: input),
              CockpitUnfulfillableGoals.pausesIdleRounds(cause, hasLead: hasLead) else { return nil }
        CockpitOrchestrationLog.logger.debug(
            "unfulfillable goal in \(session.project, privacy: .public): \(cause.logName, privacy: .public)",
        )
        return .init(
            goal: goal,
            waitingFor: CockpitUnfulfillableGoals.waitingFor(cause, hasLead: hasLead),
            since: Date(),
        )
    }

    /// The Cockpit's own wait for a goal that cannot be met any more, else the loop check's. Its own goes
    /// first: it names the cause and asks the worker's lead, while a loop of "Unverändert: Ich warte auf den
    /// Lead" would go to the coordinator in the session's words (TC#190).
    func loopingOrUnfulfillableGoalWait(_ session: WorkspaceSession, transcript: ClaudeTranscript) async
        -> ClaudeGoalWait? {
        if let wait = await unfulfillableGoalWait(session, transcript: transcript) {
            return wait
        }
        return CockpitClaudeGoalLoops.wait(in: transcript, storedGoal: CockpitClaudeGoals.goal(for: session.id))
    }

    /// Clears a paused/unfulfillable Claude goal via `--resume -- '/goal clear'` (measured on 2.1.337);
    /// falls back to marked typing with notice when relaunch cannot be used (e.g. API/remote).
    @discardableResult
    func typeGoalClearWhenSlotFree(_ id: SessionID, attempts: Int = 60, tryRelaunch: Bool = true) async -> Bool {
        if tryRelaunch, let settled = await clearGoalViaRelaunchOrNotice(id) {
            return settled
        }
        let store = runtimeStore
        for attempt in 0 ..< attempts where !Task.isCancelled {
            if attempt > 0 {
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard !claudeTypingIsBusy(id) else { continue }
            let admitted = CockpitQuestionLoop.runDetached(Self.claudeTypingSlot(id)) {
                try? await Self.typeIntoClaude("/goal clear", sessionID: id, store: store)
            }
            if admitted {
                return true
            }
        }
        CockpitOrchestrationLog.logger.error("goal clear not typed: the typing slot stayed taken")
        return false
    }

    /// The one question after a pause: the worker's lead for the Cockpit's own pause, else the coordinator
    /// for a wait on an agent; the user's card follows from the wait itself (`goalWaitQuestions`).
    func askAboutPausedGoal(_ wait: ClaudeGoalWait, session: WorkspaceSession) async {
        if await !askLeadAboutPausedGoal(wait, session: session) {
            await handAgentGoalWaitToCoordinator(wait, session: session)
        }
    }

    /// Exactly one question for the Cockpit's own pause: a note to the worker's lead.
    func askLeadAboutPausedGoal(_ wait: ClaudeGoalWait, session: WorkspaceSession) async -> Bool {
        guard wait.waitingFor.hasPrefix(CockpitUnfulfillableGoals.marker) else { return false }
        let reported = await reportedDelegation(for: session)
        guard let lead = unfulfillableGoalLead(for: session, reported: reported) else { return false }
        let delegationID = reported?.id ?? CockpitWorkerLinks.shared.links[session.id]?.delegationID
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        CockpitWorkerLinks.shared.queue(
            CockpitUnfulfillableGoals.leadNote(
                label: label, delegationID: delegationID, waitingFor: wait.waitingFor, reported: reported != nil,
            ),
            for: lead, sender: .cockpit,
        )
        CockpitOrchestrationLog.logger.notice("paused goal in \(session.project, privacy: .public) asked its lead")
        return true
    }

    /// A new goal for a Claude tile whose delegation is already reported: refused with a `blocked` receipt,
    /// whether the tile runs or only stores it for its next start. True when refused.
    func refusesGoalOnReportedDelegation(
        _ request: CockpitInboxFeature.SessionGoalRequest, session: WorkspaceSession, label: String,
        inbox: DelegationInbox,
    ) async -> Bool {
        guard request.clear != true, session.isClaudeSession,
              let reported = await reportedDelegation(for: session),
              SessionGoalReportedRefusal.refuses(request, reportedDelegation: reported.id)
        else { return false }
        await persistRuntimeControlResult(
            .init(
                requestID: request.id, applied: 0, total: 1,
                lines: [SessionGoalReportedRefusal.line(label: label, delegationID: reported.id)],
                phase: .blocked, reason: SessionGoalReportedRefusal.reason,
            ),
            inbox: inbox,
        )
        return true
    }
}
