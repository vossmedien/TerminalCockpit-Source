import CoreDomain
import Foundation
import OrchestrationFeature

/// When a supervised session's question reaches the user. Until 30.09.2026 a two-minute grace held it
/// back so the coordinator could answer first; of the coordinator's 15 answers in the journal none was
/// delivered (10 superseded, 5 cancelled), so every question only came two minutes late (FillIt). Now
/// the coordinator gets the question at once and the user after a short settle; whoever answers first
/// answers it, the other answer is not delivered (`CockpitAnswerRace`). The same for Claude and Codex
/// sessions (ADR 0025); approvals and dialogs never waited and still do not.
enum CockpitQuestionGate {
    @MainActor private static let evidence = CockpitJevEffectEvidence()
    @MainActor private static var evidenceKeys: [SessionID: String] = [:]
    /// Two question-loop ticks (`CockpitQuestionLoop.interval`). The tick that first sees a question
    /// sets `waitingSince`; ten seconds later the session was read at least once more (Claude's
    /// transcript every tick with the iPhone on, every second tick without, Codex's status every tick).
    /// A question that closes by itself within one read, such as a turn end a goal or queued message
    /// carries on or a status flickering between two turns, never rings; anything longer only delays.
    /// A question in a session's reply to a Cockpit message waits the same (`responseQuestions`).
    static let supervisedSettle = OrchestrationController.questionSettle

    /// The two minutes the coordinator had to itself before: YOLO waits at most this long for its round,
    /// and a reply question read later than this after it came (after a restart) is not handed over.
    static let coordinatorTurn: TimeInterval = 120

    /// An unsupervised session's question shows at once; a supervised one after the settle, or at
    /// once when Jev is live and sure only the user can answer it.
    static func showsNow(supervised: Bool, since: Date, now: Date, userNow: Bool = false) -> Bool {
        !supervised || userNow || now.timeIntervalSince(since) >= supervisedSettle
    }

    /// This gate can establish earlier eligibility, never that a card/banner was presented.
    @MainActor static func earlierEligibility(
        sessionID: SessionID, key: String, since: Date, now: Date, userNow: Bool,
    ) -> DecisionEffect? {
        evidenceKeys[sessionID] = key
        evidence.retain(keys: Set(evidenceKeys.values))
        guard userNow, !showsNow(supervised: true, since: since, now: now) else { return nil }
        return evidence.questionEligible(key: key, at: now)
    }
}

/// Which question of a session is open. A new instance, with its own settle, coordinator routing and
/// answer race, begins when a Claude turn ends on other words, and when a message reached the session
/// after the instance began (the coordinator's, or any turn Claude's transcript shows): the same words
/// asked again after an answer are another question, even when no read saw the turn between them.
@MainActor
enum CockpitQuestionInstance {
    private static var texts: [SessionID: String] = [:]

    /// When the session's current question was first seen, kept in `CockpitQuestionLoop.waitingSince`.
    /// `text` is nil where the words do not tell instances apart (a Codex status); `reachedAfter` is
    /// when a message last reached the session.
    static func since(_ sessionID: SessionID, asking text: String?, now: Date, reachedAfter: Date?) -> Date {
        var since = CockpitQuestionLoop.waitingSince[sessionID]
        if let text, texts.updateValue(text, forKey: sessionID) != text {
            since = nil
        }
        if let current = since, let reachedAfter, reachedAfter > current {
            since = nil
        }
        let start = since ?? now
        CockpitQuestionLoop.waitingSince[sessionID] = start
        return start
    }
}

/// Hands each question instance to the coordinator once. An attempt the coordinator could not take
/// (a round running or one within its spacing) is tried again on a later tick, never twice at once.
@MainActor
enum CockpitCoordinatorRouting {
    private(set) static var routed = Set<String>()
    private(set) static var inFlight = Set<String>()
    /// Instances handed over at least once; the coordinator still owes a round while not `routed`.
    private(set) static var asked = Set<String>()

    static func key(_ sessionID: SessionID, since: Date) -> String {
        "routed|\(sessionID.rawValue.uuidString)|\(Int(since.timeIntervalSince1970))"
    }

    /// The coordinator was handed this instance and its round has not run yet.
    static func awaits(_ key: String) -> Bool {
        asked.contains(key) && !routed.contains(key)
    }

    /// `assess` returns whether the coordinator took the question; the returned task is for tests.
    @discardableResult
    static func route(_ key: String, assess: @escaping @MainActor () async -> Bool) -> Task<Void, Never>? {
        guard !routed.contains(key), inFlight.insert(key).inserted else { return nil }
        asked.insert(key)
        return Task { @MainActor in
            if await assess() {
                // Instances pile up over days; a rare second routing of an open one is harmless.
                if routed.count > 1000 {
                    routed.removeAll()
                    asked = asked.intersection(inFlight)
                }
                routed.insert(key)
            }
            inFlight.remove(key)
        }
    }
}

extension CockpitRootView {
    /// A supervised session's question: the coordinator gets it at once, the user after the settle.
    /// Jev's verdicts are asked for either way (its learning needs them); only `.userNow` changes when
    /// the user sees it.
    func supervisedQuestionShows(_ session: WorkspaceSession, question: String, since: Date, now: Date) -> Bool {
        routeToCoordinator(session.id, since: since)
        let userNow = jevRouting(for: session, question: question, since: since) == .userNow
        let key = jevKey(sessionID: session.id, since: since, context: question)
        if let record = CockpitJev.shared.cache[key]?[.responder],
           let effect = CockpitQuestionGate.earlierEligibility(
               sessionID: session.id, key: key, since: since, now: now, userNow: userNow,
           ) {
            CockpitJev.shared.recordEffect(record, effect: effect)
        }
        return CockpitQuestionGate.showsNow(supervised: true, since: since, now: now, userNow: userNow)
    }

    /// Only when the mode lets the coordinator's answer go out by itself; observing, or suggesting
    /// without automatic answers, leaves the question to the user.
    func routeToCoordinator(_ sessionID: SessionID, since: Date) {
        guard let orchestration, orchestration.state.settings.coordinatorAnswersQuestions else { return }
        CockpitCoordinatorRouting.route(CockpitCoordinatorRouting.key(sessionID, since: since)) {
            await orchestration.assessQuestionNow(sessionID: sessionID)
        }
    }

    /// When a message last reached the session: the coordinator's own, or for a Claude tile the last
    /// turn its transcript shows (the user's, a card's, the coordinator's).
    func messageReached(_ session: WorkspaceSession) -> Date? {
        let coordinator = orchestration?.coordinatorReached[session.id]
        let turn = session.isClaudeSession ? ClaudeActivityMonitor.shared.latestUserTurn[session.id] : nil
        return [coordinator, turn].compactMap(\.self).max()
    }

    /// When the user or a message last reached the session besides the Cockpit's own answers: a key in
    /// its tile, an input the Cockpit queued for it, or a message (`messageReached`).
    func sessionInputAt(_ id: SessionID) -> Date? {
        let key = runtimeStore.runtime(for: id)?.lifecycle.lastUserKeystroke
        let message = workspaceSessions.first { $0.id == id }.flatMap(messageReached)
        return [key, CockpitWorkerLinks.shared.lastInputAt[id], message].compactMap(\.self).max()
    }

    /// A running Claude session: its transcript tells the user's own turns from notes, relays and hook
    /// feedback, so a question it went on from can still be owed (`ClosedQuestionTracker.isOwed`).
    func tellsUserTurns(_ id: SessionID) -> Bool {
        isLiveQuestionSession(id) && workspaceSessions.first { $0.id == id }?.isClaudeSession == true
    }

    /// When the user last wrote to the session themself, or the coordinator answered its question for
    /// them. Not any coordinator delivery (`coordinatorReached`): a follow-up or a wrap-up lets the
    /// session go on like a note does and is no answer either.
    func userAnsweredAt(_ id: SessionID) -> Date? {
        [ClaudeActivityMonitor.shared.userTurns[id], orchestration?.coordinatorAnswered[id]].compactMap(\.self).max()
    }

    /// With YOLO on, a supervised session's question in the terminal waits for the coordinator's round
    /// the question was handed to: before 30.09.2026 the coordinator had two minutes before YOLO's "ja",
    /// and YOLO must not take that turn away now that the user sees the question within seconds.
    func yoloWaitsForCoordinator(_ question: CockpitQuestion, now: Date = Date()) -> Bool {
        guard question.route == .terminal, let askedAt = question.askedAt,
              now.timeIntervalSince(askedAt) < CockpitQuestionGate.coordinatorTurn
        else { return false }
        return CockpitCoordinatorRouting.awaits(CockpitCoordinatorRouting.key(question.sessionID, since: askedAt))
    }
}
