import CockpitInboxFeature
import CoreDomain
import Foundation
import UserNotifications

/// The Mac notices about a session that are no question: its goal is reached, its task list is
/// done, a worker reported with steps open, a reply did not arrive. Each session has one such banner
/// under a stable identifier, in a thread apart from its questions: a newer notice replaces the
/// older one, "Aufgabenliste erledigt" and "Ziel erreicht" of one finish arrive as one banner, and
/// the banner goes once the user looked at the session, it works on, or it closed. Each notice had
/// a random identifier in the question thread before: 36 piled up in three days, one finish rang
/// twice within half a minute, and an old notice came back to the top of the thread whenever a
/// question banner there was withdrawn (30.09.2026).
@MainActor
enum CockpitSessionNotices {
    enum Kind: String {
        case goalReached, checklistDone, openSteps, replyFailed, stalled, limitSwitch, replyFlag, runtimeSwitch
        /// A worker reported to its project lead; its banner offers acceptance or a change request.
        case workerReport
        /// The user silenced this project's banners for an hour.
        case silenced

        /// A role file over the size limit went in cut: the session runs without its last sections
        /// (`CockpitRoleInstructions`). A file problem, no session of its own to link.
        case roleTextCut

        /// The parts one finished piece of work may bring, in the order the banner shows them.
        var isFinish: Bool {
            self == .goalReached || self == .checklistDone
        }

        /// A marked reply stays while its session carries on: a lead works again on a note or a result,
        /// not because the user read what it did otherwise (`CockpitReplyFlags`).
        var staysWhileWorking: Bool {
            self == .replyFlag
        }
    }

    struct Part: Equatable {
        let kind: Kind
        let title: String
        let body: String
        var limitSwitchOfferID: UUID?
        /// A worker's report to its lead: the delegation whose acceptance the banner offers.
        var reportDelegationID: String?
        /// A marked reply of a session whose mark of the same kind stands unseen: it replaces that
        /// banner, or one gone with a restart, without a sound (`CockpitReplyFlags`).
        var isQuiet = false
    }

    struct Notice: Equatable {
        var parts: [Part]
        let postedAt: Date

        var title: String {
            (parts.first { $0.kind == .goalReached } ?? parts[parts.count - 1]).title
        }

        var body: String {
            parts.sorted { $0.kind == .goalReached && $1.kind != .goalReached }.map(\.body)
                .filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    /// Parts of one finish arriving within this time join its banner without a second sound.
    static let mergeWindow: TimeInterval = 120
    /// A notice the user did not get to is history after this long.
    static let lifetime: TimeInterval = 12 * 60 * 60
    static let prefix = "session-notice-"
    static let sessionKey = "completionSessionID"
    /// Identifiers of earlier versions, removed by the sweep.
    static let legacyPrefixes = ["goal-", "checklist-", "reply-failed-"]
    static var posted: [String: Notice] = [:]
    static var lastSweep = Date.distantPast
    static var firstLook: Date?
    /// Set at start: whether the session stands paused or at its limit, so its banner offers "Fortsetzen".
    static var continueOffered: ((SessionID) -> Bool)?
    /// Takes the banners instead of the system's notification center when set (tests).
    static var sink: ((UNNotificationRequest) -> Void)?

    /// `topic` names a banner that belongs to no session: it then keeps a slot of its own instead of
    /// sharing `none` with every other sessionless notice (a role file's cut, TC#100).
    static func identifier(_ sessionID: SessionID?, topic: String? = nil) -> String {
        prefix + key(sessionID, topic: topic)
    }

    private static func key(_ sessionID: SessionID?, topic: String?) -> String {
        sessionID?.rawValue.uuidString ?? topic.map { "no-session-" + $0 } ?? "none"
    }

    /// A project's banners and questions share one thread; without a known project the session (or
    /// the topic) keeps them apart as before.
    static func threadIdentifier(_ sessionID: SessionID?, topic: String? = nil) -> String {
        if let project = sessionID.flatMap(CockpitNotificationProjects.projectID) {
            return CockpitNotificationProjects.threadIdentifier(project)
        }
        return "notices-" + key(sessionID, topic: topic)
    }

    /// The banner after `part`, and whether it rings: parts of one finish join a banner of the
    /// merge window; anything else replaces it. A quiet marked reply replaces its session's marked
    /// reply without a sound; any other banner it replaces rings as before.
    static func merged(_ part: Part, into earlier: Notice?, now: Date) -> (notice: Notice, rings: Bool) {
        if part.kind == .replyFlag, part.isQuiet, earlier?.parts.allSatisfy({ $0.kind == .replyFlag }) ?? true {
            return (Notice(parts: [part], postedAt: now), false)
        }
        if let earlier, part.kind.isFinish, now.timeIntervalSince(earlier.postedAt) < mergeWindow,
           earlier.parts.allSatisfy(\.kind.isFinish), !earlier.parts.contains(where: { $0.kind == part.kind }) {
            return (Notice(parts: earlier.parts + [part], postedAt: earlier.postedAt), false)
        }
        return (Notice(parts: [part], postedAt: now), true)
    }

    @discardableResult
    static func post(_ part: Part, sessionID: SessionID?, topic: String? = nil, now: Date = Date()) -> Bool {
        guard let (request, rings) = request(for: part, sessionID: sessionID, topic: topic, now: now) else {
            return false
        }
        if let sink {
            sink(request)
            return true
        }
        let kind = part.kind.rawValue
        CockpitNotificationTargets.add(request) { error in
            let result = error.map { "failed: \($0)" } ?? (rings ? "posted" : "merged")
            CockpitOrchestrationLog.logger.notice(
                "session notice \(kind, privacy: .public) \(result, privacy: .public)",
            )
        }
        return true
    }

    /// The banner for `part` and whether it rings, recorded as posted; nil when the project is
    /// silenced or the user closed this very notice before, so it does not come back.
    static func request(
        for part: Part, sessionID: SessionID?, topic: String? = nil, now: Date = Date(),
    ) -> (request: UNNotificationRequest, rings: Bool)? {
        if let project = sessionID.flatMap(CockpitNotificationProjects.projectID),
           CockpitProjectSilence.isSilenced(project, now: now) {
            return nil
        }
        let identifier = identifier(sessionID, topic: topic)
        let (notice, rings) = merged(part, into: posted[identifier], now: now)
        let token = CockpitDismissedNotifications.token(
            noticeFor: key(sessionID, topic: topic), kinds: notice.parts.map(\.kind.rawValue),
            body: notice.body + (part.limitSwitchOfferID.map { "|offer:\($0.uuidString)" } ?? ""),
        )
        guard !CockpitDismissedNotifications.isDismissed(token) else { return nil }
        posted[identifier] = notice
        rested.remove(identifier)
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = rings ? .default : nil
        // The project's questions and notices share one thread: one group per project.
        content.threadIdentifier = threadIdentifier(sessionID, topic: topic)
        content.categoryIdentifier = categoryIdentifier(for: part, sessionID: sessionID)
        content.userInfo = [CockpitDismissedNotifications.tokenKey: token]
        content.userInfo[sessionKey] = sessionID?.rawValue.uuidString
        content.userInfo[CockpitLimitSwitchOffers.offerKey] = part.limitSwitchOfferID?.uuidString
        content.userInfo[CockpitSessionNotificationActions.reportDelegationKey] = part.reportDelegationID
        return (UNNotificationRequest(identifier: identifier, content: content, trigger: nil), rings)
    }

    /// At most four actions; the report banner has its own, the limit offer keeps the account switch.
    static func categoryIdentifier(for part: Part, sessionID: SessionID?) -> String {
        if part.reportDelegationID != nil {
            return CockpitSessionNotificationActions.reportCategoryIdentifier
        }
        if part.limitSwitchOfferID != nil {
            return CockpitLimitSwitchOffers.categoryIdentifier
        }
        guard let sessionID else { return CockpitDismissedNotifications.plainCategoryIdentifier }
        return continueOffered?(sessionID) == true
            ? CockpitSessionNotificationActions.continueCategoryIdentifier
            : CockpitSessionNotificationActions.sessionCategoryIdentifier
    }

    /// What became of the session a banner is about.
    enum SessionState {
        case gone, inFront, working, resting
    }

    /// Banners whose session rested since they came: it working again means the user carried on.
    static var rested = Set<String>()

    /// A banner goes once its session is gone or in front of the user, once the user wrote to it after
    /// the banner came (`userTurnAt`, from its history, wherever it was typed), once it works again after
    /// it rested (still finishing the turn the list ended in is no carrying on), and after `lifetime`.
    /// The half-minute sweep alone saw no short turn of an answer, so such a banner stayed until the tile
    /// was opened (13.10.2026).
    static func withdraws(
        _ state: SessionState, postedAt: Date, now: Date, hasRested: Bool, userTurnAt: Date? = nil,
    ) -> Bool {
        if let userTurnAt, userTurnAt > postedAt {
            return true
        }
        // A session that works on for hours keeps no banner past its lifetime either.
        if now.timeIntervalSince(postedAt) >= lifetime {
            return true
        }
        return switch state {
        case .gone, .inFront: true
        case .working: hasRested
        case .resting: now.timeIntervalSince(postedAt) >= lifetime
        }
    }

    /// Withdraws the banners that may go and every banner of earlier versions.
    static func sweep(
        now: Date = Date(), state: (SessionID?) -> SessionState, userTurn: (SessionID?) -> Date? = { _ in nil },
    ) async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let gone = delivered.compactMap { notification -> String? in
            let identifier = notification.request.identifier
            if legacyPrefixes.contains(where: identifier.hasPrefix) {
                return identifier
            }
            guard identifier.hasPrefix(prefix) else { return nil }
            let session = UUID(uuidString: String(identifier.dropFirst(prefix.count))).map(SessionID.init(rawValue:))
            let current = state(session)
            let withdrawn = withdraws(
                current, postedAt: notification.date, now: now,
                hasRested: rested.contains(identifier)
                    && posted[identifier]?.parts.contains(where: \.kind.staysWhileWorking) != true,
                userTurnAt: userTurn(session),
            )
            if current == .resting {
                rested.insert(identifier)
            }
            return withdrawn ? identifier : nil
        }
        guard !gone.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: gone)
        for identifier in gone {
            posted[identifier] = nil
            rested.remove(identifier)
        }
        CockpitOrchestrationLog.logger.notice("withdrew \(gone.count) session notices")
    }
}

extension CockpitRootView {
    /// Every half minute with the question loop, once the workspace has settled after launch: a
    /// tile not yet restored would count as gone. A stopped tile's notice stays its lifetime; one
    /// of a closed tile or of one no longer in the workspace goes: 46 of 59 banners in Notification
    /// Center belonged to closed tiles (13.10.2026).
    func withdrawSeenSessionNotices(now: Date = Date()) {
        let start = CockpitSessionNotices.firstLook ?? now
        CockpitSessionNotices.firstLook = start
        guard didBootstrapWorkspace, now.timeIntervalSince(start) >= CockpitStaleQuestionNotifications.settle,
              now.timeIntervalSince(CockpitSessionNotices.lastSweep) >= 30
        else { return }
        CockpitSessionNotices.lastSweep = now
        let statuses = sessionPresentationFacts().statuses
        let open = openTileSessionIDs
        let states = Dictionary(workspaceSessions.map {
            ($0.id, open.contains($0.id) ? noticeState(of: $0, status: statuses[$0.id] ?? .checking) : .gone)
        }) { first, _ in first }
        if let retained = retainedEntrySessionIDs {
            CockpitClaudeGoalWaits.retain(
                open: Set(workspaceSessions.filter { $0.isClaudeSession && retained.contains($0.id) }.map(\.id)),
                workspace: Set(allWorkspaceSessions.map(\.id)),
            )
        }
        let turns = Dictionary(workspaceSessions.compactMap { session in
            userTurnAt(session.id).map { (session.id, $0) }
        }) { first, _ in first }
        CockpitReplyFlags.shared.withdraw(states: states, userTurns: turns, now: now)
        Task {
            // A reply that reached no session has no session to look at; it stays its lifetime.
            await CockpitSessionNotices.sweep(now: now, state: { session in
                session.map { states[$0] ?? .gone } ?? .resting
            }, userTurn: { $0.flatMap { turns[$0] } })
        }
    }

    /// When the user last wrote to a session themself: a key in its tile, or an own turn its history
    /// shows (Claude's transcript, a Codex runtime's snapshot), which also counts while it is out of view.
    func userTurnAt(_ id: SessionID) -> Date? {
        [
            runtimeStore.runtime(for: id)?.lifecycle.lastUserKeystroke,
            ClaudeActivityMonitor.shared.userTurns[id], orchestration?.liveSnapshots[id]?.lastUserTurnAt,
        ].compactMap(\.self).max()
    }

    private func noticeState(of session: WorkspaceSession, status: SessionStatus) -> CockpitSessionNotices
        .SessionState {
        if isInFront(session.id) {
            return .inFront
        }
        guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else { return .resting }
        return status.isBusy ? .working : .resting
    }
}
