import CompanionAPI
import CoreDomain
import Foundation

/// The notifications a session's task list raises: its list is done, or a worker reported
/// success while steps of its list were still open. Each list rings once, across restarts too.
/// The iPhone gets the same push, unless the user has that session in front of them on the Mac.
@MainActor
enum SessionChecklistNotices {
    static let key = "cockpit.checklist.announced"

    static func announceFinished(
        _ finished: [SessionID: SessionChecklist],
        project: (SessionID) -> String?,
        inFront: (SessionID) -> Bool,
        defaults: UserDefaults = .cockpit,
    ) {
        guard !finished.isEmpty else { return }
        var announced = defaults.stringArray(forKey: key) ?? []
        for (sessionID, list) in finished {
            let marker = marker(sessionID, list)
            guard !announced.contains(marker), let project = project(sessionID) else { continue }
            announced.append(marker)
            post(
                .checklistDone, project: project,
                title: String(localized: "\(project): Aufgabenliste erledigt", bundle: .main),
                body: String(localized: "Alle \(list.total) Schritte sind abgehakt.", bundle: .main)
                    + (list.items.last.map { " " + String(localized: "Zuletzt: \($0.title)", bundle: .main) } ?? ""),
                sessionID: sessionID, toPhone: !inFront(sessionID),
            )
        }
        defaults.set(Array(announced.suffix(200)), forKey: key)
    }

    /// A worker says it is done, its own list says otherwise: the requester's user should look.
    static func announceOpenSteps(
        _ list: SessionChecklist?, worker: SessionID, requesterProject: String, toPhone: Bool,
    ) {
        guard let list, list.total > 0, !list.isComplete else { return }
        let open = list.items.filter { $0.state != .done }
        post(
            .openSteps, project: requesterProject,
            title: String(localized: "\(requesterProject): Worker fertig, \(open.count) Schritte offen", bundle: .main),
            body: open.prefix(4).map { "– \($0.title)" }.joined(separator: "\n"),
            sessionID: worker, toPhone: toPhone,
        )
    }

    /// The session and its steps; the same list done again later does not ring twice.
    nonisolated static func marker(_ sessionID: SessionID, _ list: SessionChecklist) -> String {
        sessionID.rawValue.uuidString + "|" + CockpitNotificationLedger.fingerprint(
            of: list.items.map(\.title).joined(separator: "|"),
        )
    }

    private static func post(
        _ event: CompanionMilestone.Event, project: String, title: String, body: String, sessionID: SessionID,
        toPhone: Bool,
    ) {
        let body = String(NotificationPlainText.from(body).prefix(300))
        if toPhone {
            pushToPhone(.init(
                milestoneID: UUID().uuidString, event: event, sessionID: sessionID.rawValue, project: project,
                title: title, body: body, at: Date(),
            ))
        }
        // One banner per session: a goal reached with the list becomes part of it.
        CockpitSessionNotices.post(
            .init(kind: event == .checklistDone ? .checklistDone : .openSteps, title: title, body: body),
            sessionID: sessionID,
        )
    }

    static func pushToPhone(_ milestone: CompanionMilestone) {
        let companion = CockpitCompanion.shared
        guard companion.level != .off, CockpitNotificationTargets.reachesPhone() else { return }
        Task { await companion.bridge.publishMilestone(milestone, level: companion.level) }
    }
}
