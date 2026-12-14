import CoreDomain
import Foundation
import ProjectFeature

/// Why finished workers stay, per delegation. Several passes judge the same worker in one housekeeping
/// round, each with its own reason; a "last reason" alone made them overwrite each other and logged every
/// round anew (build 1768: about 12,800 lines in 3 h). The latest reason answers "Warum dieser Status?",
/// the log gets each reason once per hour (`reasonLogRepeat`).
@MainActor
enum CockpitWorkerRetention {
    /// The latest reason; what "Warum dieser Status?" shows.
    static var lastReason: [String: String] = [:]
    /// Reasons already logged per delegation, oldest first.
    static var loggedReasons: [String: [String]] = [:]
    static let loggedReasonLimit = 16
    /// When each of those reasons was last logged.
    static var reasonLoggedAt: [String: [String: Date]] = [:]
    /// TC#183: an unchanged reason is logged again after an hour. Once per run was not enough: the system
    /// log keeps a few hours, and b85e9f3c and four more workers stayed 30 hours with no line left to read.
    static let reasonLogRepeat: TimeInterval = 60 * 60
    /// The last cleanup attempt of a closed worker's worktree, and how long until the next one.
    static var retireAttempts: [String: Date] = [:]
    static let retireRetry: TimeInterval = 10 * 60
    /// A stopped Claude tile's transcript is read at most every five minutes per tile.
    static var goalReads: [SessionID: (at: Date, goal: SessionGoalSnapshot?)] = [:]
    static let goalReadInterval: TimeInterval = 5 * 60
    /// Delegation ID → refs fingerprint of the last negative merge check of a tile-less worker link.
    static var mergeChecks: [String: String] = [:]
    /// The last negative acceptance contract: its several Git commands wait for a change or five minutes.
    static var contractChecks: [String: (at: Date, facts: String)] = [:]
    /// What Git last said against a worker without worktree, for at most five minutes.
    static var removedChecks: [String: (at: Date, hold: String)] = [:]
    /// The integration proof of a worker without worktree that never reported, for five minutes.
    static var integrationChecks: [String: (at: Date, proof: WorktreeIntegrationProof)] = [:]
    /// Why an external agent's reported worker stays, by delegation, while its checkouts are unchanged.
    static var externalGitHolds = GitUnchangedAnswers<String>(net: retireRetry)
    /// Unanswered workers whose worktree Git last found dirty, while it is unchanged.
    static var dirtyWorktrees = GitUnchangedAnswers<Bool>()
    /// Delegations whose branch Git last found not merged (or could not judge), while nothing changed.
    static var unmergedBranches = GitUnchangedAnswers<Bool>(net: retireRetry)
    typealias WorkerGitState = (integration: GitWorkerIntegration, clean: Bool?)
    /// A worker's integration and worktree state as Git last read them, while nothing changed.
    static var workerGitStates = GitUnchangedAnswers<WorkerGitState>()
    /// The last failed close of a worker without worktree; each try records and rolls back a completion.
    static var closeAttempts: [String: Date] = [:]

    /// A live Codex original that does not confirm rest: an active goal or an unreadable runtime.
    static let idleUnconfirmed = "Laufzeit bestätigt keine Ruhe (Ziel aktiv oder nicht lesbar)"

    /// A finished worker that stays names what holds its tile, in "Warum dieser Status?".
    /// An external agent's worker has no link: its worktree names the delegation.
    @MainActor static func explanation(for session: WorkspaceSession) -> [String] {
        let id: String? = if let link = CockpitWorkerLinks.shared.links[session.id] {
            link.reported || CockpitRemovedWorktrees.missing[session.id] != nil ? link.delegationID : nil
        } else {
            CockpitRemovedWorktrees.delegationID(ofWorktree: session.path)
        }
        guard let id, let reason = lastReason[id] else { return [] }
        let line = String(localized: "Schließt noch nicht: \(reason)", bundle: .main)
        guard let step = nextStep(for: reason) else { return [line] }
        return [line, String(localized: "Nächster Schritt: \(step)", bundle: .main)]
    }

    /// What ends the hold; nil where it ends by itself.
    static func nextStep(for reason: String) -> String? {
        let steps: [(marks: [String], step: String)] = [
            (
                ["ausgewählt oder fokussiert"],
                "Andere Kachel wählen oder die App wechseln; dann schließt sie von selbst.",
            ),
            (
                ["keine eigene Arbeit", "kein eigener Commit"],
                "Arbeit im Branch nachholen oder den Branch verwerfen; danach schließt die Kachel von selbst.",
            ),
            (
                ["noch nicht integriert", "ungemergter Commit", "nur lokal", "nicht per Abstammung"],
                "Branch integrieren lassen oder verwerfen; danach schließt die Kachel von selbst.",
            ),
            (["uncommittete Änderungen", "nicht sauber"], "Änderungen committen oder verwerfen."),
            (["ungesendete Eingabe"], "Eingabe absenden oder löschen."),
            (["offene Frage"], "Frage in der Kachel beantworten."),
            (["Lead verlangt Änderungen"], "Änderungen umsetzen lassen oder den Auftrag beim Lead beenden."),
            (
                ["Ergebnis nicht prüfbar", "Worktree nicht lesbar"],
                "Projektordner prüfen oder die Kachel von Hand schließen.",
            ),
            (["zustellung an den Lead nicht belegt"], "Bericht beim Lead prüfen oder die Kachel von Hand schließen."),
            (["bestätigt keine Ruhe"], "Ziel in der Kachel beenden oder die Kachel von Hand schließen."),
            (["Schließen unbestätigt"], "Neuer Versuch in zehn Minuten; die Kachel braucht dafür ihre Laufzeit."),
            (["gestoppt"], "Stopp aufheben oder die Kachel von Hand schließen."),
        ]
        return steps.first { $0.marks.contains(where: reason.contains) }?.step
    }

    /// Says why an unaccepted worker stays: its result is not published yet. Always false.
    static func unpublished(_ link: WorkerLink) -> Bool {
        note(link.delegationID, "wartet auf Push oder Lead-Abnahme")
        return false
    }

    static func note(_ delegationID: String, _ reason: String) {
        _ = record(delegationID, reason)
    }

    /// True when the reason was logged. Bounded: a reason falls out after sixteen newer ones.
    static func record(_ delegationID: String, _ reason: String, now: Date = Date()) -> Bool {
        lastReason[delegationID] = reason
        return log(delegationID, reason, now: now)
    }

    /// A pointer to the rule that decides instead: logged like a reason, but it never replaces the reason
    /// that rule gave in the same pass ("Warum dieser Status?" keeps it).
    @discardableResult
    static func explain(_ delegationID: String, _ reason: String, now: Date = Date()) -> Bool {
        if lastReason[delegationID] == nil {
            lastReason[delegationID] = reason
        }
        return log(delegationID, reason, now: now)
    }

    private static func log(_ delegationID: String, _ reason: String, now: Date) -> Bool {
        var times = reasonLoggedAt[delegationID] ?? [:]
        if let last = times[reason], now.timeIntervalSince(last) < reasonLogRepeat {
            return false
        }
        var logged = (loggedReasons[delegationID] ?? []).filter { $0 != reason }
        logged.append(reason)
        logged = Array(logged.suffix(loggedReasonLimit))
        times[reason] = now
        loggedReasons[delegationID] = logged
        reasonLoggedAt[delegationID] = times.filter { logged.contains($0.key) }
        CockpitOrchestrationLog.logger.notice(
            "worker \(delegationID, privacy: .public) kept: \(reason, privacy: .public)",
        )
        return true
    }

    /// False while the same facts failed the acceptance contract within the last five minutes.
    static func contractCheckDue(_ delegationID: String, facts: String, now: Date) -> Bool {
        guard let last = contractChecks[delegationID], last.facts == facts else { return true }
        return now.timeIntervalSince(last.at) >= goalReadInterval
    }

    static func closeAttemptDue(_ delegationID: String, now: Date) -> Bool {
        now.timeIntervalSince(closeAttempts[delegationID] ?? .distantPast) >= retireRetry
    }
}

/// TC#183 (Nachtrag 3.12.2026): which linked workers a closing rule judges. b85e9f3c, 707cf644, 6d9d3f64,
/// 5b230e05 and ddb417a2 were reported and accepted, yet `closeFinishedWorkerTiles` and
/// `closeUnansweredWorkerTiles` passed them by in silence for 30 hours. Every reported worker a rule passes
/// by now names the rule that decides instead; only an open delegation and a closed tile whose CLI ended
/// (nothing of it is open) stay silent.
extension CockpitWorkerRetention {
    enum Skip: Equatable {
        case judge
        case silent
        /// Another rule decides; logged as a pointer (`explain`).
        case elsewhere(String)
    }

    static let hiddenCLI = "Kachel geschlossen, CLI läuft noch; Prozessfreigabe nach Abnahme oder Abbruch entscheidet"
    static let removedWorktreeRule = "Worktree entfernt; Regel für Kacheln ohne Worktree entscheidet"

    static func finishedSkip(_ link: WorkerLink, visible: Bool, processMayRun: Bool, worktreeRemoved: Bool) -> Skip {
        guard link.reported else { return .silent }
        guard visible else { return processMayRun ? .elsewhere(hiddenCLI) : .silent }
        if worktreeRemoved {
            return .elsewhere(removedWorktreeRule)
        }
        // TC#183: any other outcome closes by the rule without lead decision, also once accepted.
        let outcome = link.outcome?.rawValue ?? "unbekannt"
        guard link.outcome != .success else { return .judge }
        return .elsewhere("Ergebnis \(outcome): Regel ohne Lead-Entscheidung entscheidet")
    }

    static func unansweredSkip(
        _ link: WorkerLink, visible: Bool, processMayRun: Bool, worktreeRemovedReported: Bool, isLead: Bool,
    ) -> Skip {
        guard visible else { return link.reported && processMayRun ? .elsewhere(hiddenCLI) : .silent }
        if worktreeRemovedReported {
            return .elsewhere(removedWorktreeRule)
        }
        return isLead ? .elsewhere("Projektlead wird nie automatisch geschlossen") : .judge
    }

    /// Whether the rule judges the worker; a pointer to another rule is logged on the way.
    static func judges(_ skip: Skip, _ delegationID: String) -> Bool {
        switch skip {
        case .judge: return true
        case .silent: return false
        case let .elsewhere(reason):
            explain(delegationID, reason)
            return false
        }
    }
}

extension CockpitRootView {
    func finishedWorkerSkip(_ session: WorkspaceSession, link: WorkerLink) -> CockpitWorkerRetention.Skip {
        let visible = workspaceTiles.isVisible(session.id)
        return CockpitWorkerRetention.finishedSkip(
            link, visible: visible, processMayRun: !visible && workerProcessMayRun(session.id),
            worktreeRemoved: CockpitRemovedWorktrees.removed.contains(session.id),
        )
    }

    func unansweredWorkerSkip(_ session: WorkspaceSession, link: WorkerLink) -> CockpitWorkerRetention.Skip {
        let visible = workspaceTiles.isVisible(session.id)
        return CockpitWorkerRetention.unansweredSkip(
            link, visible: visible, processMayRun: !visible && workerProcessMayRun(session.id),
            worktreeRemovedReported: CockpitRemovedWorktrees.reported.contains(session.id),
            isLead: orchestration?.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id)
                != .nonLead,
        )
    }
}
