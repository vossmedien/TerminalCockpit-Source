import CoreDomain
import Foundation

extension CockpitRootView {
    /// Read-only composition: asynchronous notification work remains with the banner adapter.
    func installQuestionNotificationBindings() {
        questionCenter.replySource = { notificationSource($0.sessionID) }
        CockpitNotificationProjects.resolve = { id in
            workspaceSessions.first { $0.id == id }?.projectID
        }
        CockpitSessionNotices.continueOffered = { id in
            guard let session = workspaceSessions.first(where: { $0.id == id }) else { return false }
            return [.paused, .limited].contains(sessionStatus(for: session)) || userPausedGoal(session)
        }
        let delegate = CockpitQuestionNotificationDelegate.shared
        // "Zurückstellen (1 Std.)": the same durable snooze as the card's; it withdraws the banner and
        // brings it back once when the hour is up (`CockpitQuestionSnoozeStore`).
        delegate.snooze = { id in
            guard let question = questionCenter.questionForBanner(id) else { return }
            questionCenter.snooze(question, for: .oneHour)
        }
        delegate.silence = { session in silenceProjectNotifications(of: session) }
        delegate.continueSession = { session in continueSessionByUser(session) }
        delegate.acceptReport = { lead, _ in
            // The app's acceptance needs its review gate and evidence; opening the lead's session is
            // the existing way there, not a second acceptance path.
            guard isPrimaryWindow else { return }
            openConnectedSession(lead)
        }
        delegate.requestChanges = { lead, delegation, text in
            requestReportChanges(lead: lead, delegation: delegation, finding: text)
        }
        guard let system = questionCenter.notificationCenter as? SystemQuestionBannerCenter else { return }
        system.bindSource = { question in
            guard let source = notificationSource(question.sessionID) else { return { false } }
            return { source == notificationSource(question.sessionID) }
        }
        installWorkerReportWatch()
    }

    /// A reported worker of a bound project lead gets one banner: the lead's report sits in its chat,
    /// and the banner offers acceptance there or a change request. Existing links only, no new right.
    private func installWorkerReportWatch() {
        guard !CockpitWorkerReportWatch.started else { return }
        CockpitWorkerReportWatch.started = true
        Task { @MainActor in
            // Abfrageschleife: Takt 30 s, prüft nur bereits gebundene In-Memory-Verknüpfungen, kein Netzpolling; Grenze ist der Abbruch der Task (Prozessende).
            while !Task.isCancelled {
                noteReportedWorkersForLeads()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private func noteReportedWorkersForLeads() {
        let leads = Set(orchestration?.state.settings.projectLeads?.map(\.sessionID) ?? [])
        guard !leads.isEmpty else { return }
        let now = Date()
        for (worker, link) in CockpitWorkerLinks.shared.links
            where link.reported && leads.contains(link.parent) && link.accepted != true {
            guard let reportedAt = link.reportedAt,
                  now.timeIntervalSince(reportedAt) < CockpitSessionNotices.lifetime else { continue }
            let lead = workspaceSessions.first { $0.id == link.parent }
            let label = workspaceSessions.first { $0.id == worker }
                .map { SessionDisplayName.label(for: $0, among: workspaceSessions) }
                ?? worker.rawValue.uuidString
            CockpitSessionNotices.postWorkerReport(
                delegationID: link.delegationID, lead: link.parent, workerLabel: label,
                project: lead?.project ?? String(localized: "Projekt", bundle: .main),
            )
        }
    }
}

@MainActor
enum CockpitWorkerReportWatch {
    static var started = false
}

/// One thread per project: a project's questions and notices reach Notification Center grouped,
/// which is what macOS shows as one stack. Bound at start from the open workspace.
@MainActor
enum CockpitNotificationProjects {
    static var resolve: (SessionID) -> ProjectID? = { _ in nil }

    static func projectID(of sessionID: SessionID) -> ProjectID? {
        resolve(sessionID)
    }

    static func threadIdentifier(_ projectID: ProjectID) -> String {
        "project-" + projectID.rawValue.uuidString
    }
}

/// "1 h stumm": the project's new banners stay away for an hour, its questions and tiles do not.
/// Only the banner is held back — the app keeps showing everything.
@MainActor
enum CockpitProjectSilence {
    static let key = "cockpit.project.notification-silence"
    static let duration: TimeInterval = 60 * 60
    /// The store the banners read; tests point it at their own suite.
    static var defaults: UserDefaults = .cockpit

    static func silence(_ projectID: ProjectID, now: Date = Date(), defaults: UserDefaults? = nil) {
        let defaults = defaults ?? Self.defaults
        var stored = stored(defaults)
        stored[projectID.rawValue.uuidString] = now.addingTimeInterval(duration).timeIntervalSince1970
        defaults.set(stored, forKey: key)
    }

    static func isSilenced(
        _ projectID: ProjectID?, now: Date = Date(), defaults: UserDefaults? = nil,
    ) -> Bool {
        guard let projectID, let until = stored(defaults ?? Self.defaults)[projectID.rawValue.uuidString]
        else { return false }
        return until > now.timeIntervalSince1970
    }

    private static func stored(_ defaults: UserDefaults) -> [String: Double] {
        defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
    }
}

extension CockpitSessionNotices {
    static let workerReportKey = "cockpit.worker-report.notified"

    /// A worker's report to its lead: one banner per delegation, never a second after a restart.
    @discardableResult
    static func postWorkerReport(
        delegationID: String, lead: SessionID, workerLabel: String, project: String,
        defaults: UserDefaults = .cockpit,
    ) -> Bool {
        var notified = defaults.stringArray(forKey: workerReportKey) ?? [] // oldest first, so the trim drops those
        guard !notified.contains(delegationID) else { return false }
        let posted = post(.init(
            kind: .workerReport, title: String(localized: "\(project): Worker-Report", bundle: .main),
            body: String(
                localized: "\(workerLabel) hat gemeldet. Abnehmen oder Änderungen anfordern.", bundle: .main,
            ),
            reportDelegationID: delegationID,
        ), sessionID: lead)
        guard posted else { return false }
        notified.append(delegationID)
        defaults.set(Array(notified.suffix(500)), forKey: workerReportKey)
        return true
    }
}
