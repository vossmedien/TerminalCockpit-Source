import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import SwiftUI
import UserNotifications

/// "Ziel beenden" and "Session stoppen" on a session's banner and question card. Some goals kept
/// asking the same thing long after the user had said "wir stoppen hier" (user, 17.11.2026); the
/// user ends them where the ask reaches them. Both run the existing paths as the user's own action:
/// the goal end of `cockpit_session_goal` clear (`endSessionGoal`, tile and history stay) and the
/// tile's stop with its restart lock (`executeScopeStop`, history and goal stay). A delegated worker
/// that has not reported ends its delegation with one abort report, which frees its file claims.
enum CockpitSessionNotificationActions {
    enum Kind: String, CaseIterable, Sendable {
        case endGoal = "cockpit.session.end-goal"
        case stop = "cockpit.session.stop"

        var title: String {
            switch self {
            case .endGoal: String(localized: "Ziel beenden", bundle: .main)
            case .stop: String(localized: "Session stoppen", bundle: .main)
            }
        }

        /// What the card's confirmation says before the action runs.
        var confirmation: String {
            switch self {
            case .endGoal: String(
                    localized: "Das Ziel endet wie mit /goal clear. Kachel und Verlauf bleiben.", bundle: .main,
                )
            case .stop: String(
                    localized: "Der Prozess endet und startet nicht von selbst neu. Verlauf und Ziel bleiben.",
                    bundle: .main,
                )
            }
        }
    }

    /// A banner without buttons of its own for a session (open-only questions, notices).
    nonisolated static let sessionCategoryIdentifier = "cockpit.session"
    /// The same, with "Fortsetzen" for a paused or limit-stopped session.
    nonisolated static let continueCategoryIdentifier = "cockpit.session.continue"
    /// A worker's report to its lead: accept it in the app, or ask for changes in a text reply.
    nonisolated static let reportCategoryIdentifier = "cockpit.report"
    nonisolated static let continueAction = "cockpit.session.continue"
    nonisolated static let snoozeAction = "cockpit.question.snooze"
    nonisolated static let silenceAction = "cockpit.project.silence"
    nonisolated static let acceptReportAction = "cockpit.report.accept"
    nonisolated static let changesReportAction = "cockpit.report.changes"
    /// The delegation a report banner is about, read back with its lead session.
    nonisolated static let reportDelegationKey = "reportDelegationID"

    /// Destructive: macOS shows them red, apart from the answer, so a stray click is no reply.
    static var actions: [UNNotificationAction] {
        Kind.allCases.map { UNNotificationAction(identifier: $0.rawValue, title: $0.title, options: [.destructive]) }
    }

    /// "Zurückstellen (1 Std.)": the question leaves the waiting count and comes back once in an hour while
    /// it is still open; 4 Std. and 08:00 are on its card (four buttons at most, user 26.11.2026).
    static var snoozeNotificationAction: UNNotificationAction {
        UNNotificationAction(
            identifier: snoozeAction, title: String(localized: "Zurückstellen (1 Std.)", bundle: .main), options: [],
        )
    }

    /// "1 h stumm": no new banner of this project for an hour; the app keeps the question.
    static var silenceNotificationAction: UNNotificationAction {
        UNNotificationAction(
            identifier: silenceAction, title: String(localized: "1 h stumm", bundle: .main), options: [],
        )
    }

    /// Four at most, as macOS shows them: the offer stays next to the two session actions.
    static var sessionCategory: UNNotificationCategory {
        category(sessionCategoryIdentifier, actions: [silenceNotificationAction] + actions)
    }

    static var sessionContinueCategory: UNNotificationCategory {
        let resume = UNNotificationAction(
            identifier: continueAction, title: String(localized: "Fortsetzen", bundle: .main), options: [],
        )
        return category(continueCategoryIdentifier, actions: [resume, silenceNotificationAction] + actions)
    }

    /// No direct decision from the banner: the app's acceptance needs its review gate and evidence,
    /// so "Abnehmen" opens the lead's session and "Änderungen anfordern" takes the finding as text.
    static var reportCategory: UNNotificationCategory {
        category(reportCategoryIdentifier, actions: [
            UNNotificationAction(
                identifier: acceptReportAction, title: String(localized: "Abnehmen", bundle: .main),
                options: [.foreground],
            ),
            UNTextInputNotificationAction(
                identifier: changesReportAction,
                title: String(localized: "Änderungen anfordern", bundle: .main),
                textInputButtonTitle: String(localized: "Senden", bundle: .main),
                textInputPlaceholder: String(localized: "Was soll geändert werden?", bundle: .main),
            ),
            silenceNotificationAction,
        ])
    }

    static var allCategories: Set<UNNotificationCategory> {
        [sessionCategory, sessionContinueCategory, reportCategory]
    }

    private static func category(_ identifier: String, actions: [UNNotificationAction]) -> UNNotificationCategory {
        UNNotificationCategory(
            identifier: identifier, actions: Array(actions.prefix(4)), intentIdentifiers: [],
            options: [.customDismissAction],
        )
    }

    /// The session a banner is about: a question's or a session notice's.
    nonisolated static func session(of info: [AnyHashable: Any]) -> SessionID? {
        let value = info[CockpitQuestionNotifications.sessionKey] as? String
            ?? info["completionSessionID"] as? String
        return value.flatMap(UUID.init(uuidString:)).map(SessionID.init(rawValue:))
    }

    @MainActor static var inFlight = Set<SessionID>()
}

/// The card's two actions; only in the primary window, which alone runs them. The date is a banner's:
/// a goal set after it is not the one the banner was about.
struct SessionEndActions {
    var perform: @MainActor (CockpitSessionNotificationActions.Kind, SessionID, Date?) -> Void = { _, _, _ in }
}

extension EnvironmentValues {
    @Entry var sessionEndActions: SessionEndActions?
}

extension CockpitRootView {
    var sessionEndActions: SessionEndActions? {
        isPrimaryWindow ? SessionEndActions(perform: endSessionByUser) : nil
    }

    /// One action per session at a time; a second click while it runs does nothing.
    func endSessionByUser(_ kind: CockpitSessionNotificationActions.Kind, sessionID: SessionID, notifiedAt: Date?) {
        guard isPrimaryWindow, CockpitSessionNotificationActions.inFlight.insert(sessionID).inserted else { return }
        guard let session = revivedSession(where: { $0.id == sessionID }) else {
            CockpitSessionNotificationActions.inFlight.remove(sessionID)
            noticeSessionEnd(nil, title: kind.title, body: String(
                localized: "Die Session der Mitteilung ist nicht mehr offen.", bundle: .main,
            ))
            return
        }
        Task {
            defer { CockpitSessionNotificationActions.inFlight.remove(sessionID) }
            switch kind {
            case .endGoal: await endGoalByUser(session, notifiedAt: notifiedAt)
            case .stop: await stopByUser(session)
            }
        }
    }

    /// Only a goal that still runs, and not one set after the banner: a worker whose goal is met and
    /// that is writing its report keeps its delegation.
    private func endGoalByUser(_ session: WorkspaceSession, notifiedAt: Date?) async {
        do {
            let goal = try await readSessionGoal(session)
            guard ![.absent, .complete, .unknown].contains(goal.state) else {
                noticeSessionEnd(
                    session.id, title: String(localized: "Kein laufendes Ziel", bundle: .main),
                    body: String(localized: "Die Session hat kein Ziel mehr, das enden könnte.", bundle: .main),
                )
                return
            }
            if let notifiedAt, let setAt = try await goalSetDate(session, goal: goal), setAt > notifiedAt {
                throw NativeControlError(String(
                    localized: "Das Ziel ist neuer als die Mitteilung; bitte in der Kachel beenden.", bundle: .main,
                ))
            }
            let line = try await endSessionGoal(
                session, reason: String(localized: "vom Nutzer beendet", bundle: .main),
                expectedObjective: goal.objective, interruptsTurn: true,
            )
            let ended = await settleGoalEndedWorker(session)
            CockpitOrchestrationLog.logger.notice("user ended the goal in \(session.project, privacy: .public)")
            noticeSessionEnd(
                session.id,
                title: String(localized: "Ziel beendet", bundle: .main),
                body: line
                    + (ended ? " " + String(localized: "Delegation mit Abbruchbericht beendet.", bundle: .main) : ""),
            )
        } catch {
            noticeSessionEnd(
                session.id,
                title: String(localized: "Ziel nicht beendet", bundle: .main),
                body: error.localizedDescription,
            )
        }
    }

    private func goalSetDate(_ session: WorkspaceSession, goal: SessionGoalSnapshot) async throws -> Date? {
        if session.isClaudeSession {
            return try await readClaudeGoalTranscript(session).goalSetAt
        }
        // The app server counts seconds; milliseconds are read as such all the same.
        return goal.native?.createdAt.map { TimeInterval($0) }
            .map { Date(timeIntervalSince1970: $0 > 100_000_000_000 ? $0 / 1000 : $0) }
    }

    private func stopByUser(_ session: WorkspaceSession) async {
        guard let report = await executeScopeStop(.session(session.id, includesWorkers: false), origin: .user) else {
            noticeSessionEnd(session.id, title: String(localized: "Stopp läuft schon", bundle: .main), body: String(
                localized: "Für \(session.session) läuft bereits ein Stopp.", bundle: .main,
            ))
            return
        }
        guard report.failures.isEmpty else {
            noticeSessionEnd(session.id, title: String(localized: "Stopp unvollständig", bundle: .main), body: String(
                localized: "\(session.session) ist nicht sicher gestoppt. Bitte in der Kachel prüfen.", bundle: .main,
            ))
            return
        }
        let lead = CockpitWorkerLinks.shared.links[session.id]?.parent
        let ended = await settleStoppedWorker(session, stoppedBy: lead, cause: Self.userEndedCause)
        noticeSessionEnd(session.id, title: String(localized: "Session gestoppt", bundle: .main), body: String(
            localized: "\(session.session) bleibt mit Verlauf und Ziel erhalten und startet nicht von selbst.",
            bundle: .main,
        ) + (ended ? " " + String(localized: "Delegation mit Abbruchbericht beendet.", bundle: .main) : ""))
    }

    static let userEndedCause = "Der Nutzer hat den Worker beendet"

    /// A linked worker without a report whose goal the user ended: its delegation ends with one abort
    /// report, as for a stopped worker (`settleStoppedWorker`), though its process may still run.
    private func settleGoalEndedWorker(_ worker: WorkspaceSession, inbox: DelegationInbox = .standard) async -> Bool {
        guard let link = CockpitWorkerLinks.shared.links[worker.id], !link.reported else { return false }
        let work = await CockpitStoppedWorkerReceipt.ownWork(
            of: link, service: GitWorkspaceService(executor: CockpitGitWorkspace.executor),
        )
        guard CockpitWorkerLinks.shared.links[worker.id] == link,
              !CockpitDelegationTerminalOutcome.hasOriginalReport(link.delegationID, in: inbox) else { return false }
        let report = CockpitStoppedWorkerReceipt.report(
            link, work: work, path: Self.place(of: link), cause: Self.userEndedCause,
        )
        do { try inbox.submit(report) } catch {
            CockpitOrchestrationLog.logger.error(
                "delegation \(link.delegationID, privacy: .public) end report not written",
            )
            return false
        }
        inbox.recordSessionReport(report)
        return true
    }

    /// The outcome as a banner of its own, outside the session's thread: its buttons would offer the
    /// same action again. One place per session: without a topic all outcomes shared one banner, and
    /// ending two sessions showed only the second (TC#118 review).
    func noticeSessionEnd(_ sessionID: SessionID?, title: String, body: String) {
        let label = sessionID.flatMap { id in workspaceSessions.first { $0.id == id } }
            .map { SessionDisplayName.label(for: $0, among: workspaceSessions) }
        CockpitSessionNotices.post(
            .init(kind: .stalled, title: label.map { "\(title) · \($0)" } ?? title, body: body), sessionID: nil,
            topic: Self.sessionEndTopic(sessionID),
        )
    }

    nonisolated static func sessionEndTopic(_ sessionID: SessionID?) -> String {
        "session-end-" + (sessionID?.rawValue.uuidString ?? "none")
    }
}
