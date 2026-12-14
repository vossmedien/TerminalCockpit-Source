import CoreDomain
import Foundation

/// The hourly watchdog over all projects. On 17.11.2026 ten workers in five projects stood 11–23 h, found
/// only by comparing transcript times by hand (empty accounts, stop latches, closed processes). Each sweep
/// looks for work that stopped moving and either starts it again through a path that exists (reopen through
/// the reopen control, a Claude continuation through `sendToClaudeWhenReady`) or names it in the inbox with
/// reason and action. It builds no switch or resume path of its own: the limit switch, the limited-goal
/// resume (TC#117) and the delegation reconciliation keep theirs, and a tile one of them owns is only
/// reported. One action per stall episode, also across restarts (`CockpitStallGuardLedger`); a second sweep
/// that finds the same episode still standing reports it instead of acting again.
enum CockpitStallGuard {
    nonisolated static let interval: TimeInterval = 60 * 60
    nonisolated static let idleLimit: TimeInterval = 60 * 60
    /// New processes per sweep: a morning after a night of stalls must not start ten tiles at once.
    nonisolated static let reopensPerSweep = 3

    enum Kind: String, Codable, Sendable {
        case idleGoal, closedGoal, emptyAccount, stoppedGoal, ownedElsewhere
        case forwardedWithoutLead, startedWithoutProcess
        /// TC#52: a tile whose Cockpit tools stayed lost, a goal that keeps running into the same wall.
        case toolsDisconnected, goalLoop
        /// TC#148: a lead with open work (an undelivered input, a report it never reacted to) and no turn.
        case idleLead
    }

    enum Remedy: Equatable, Sendable {
        /// Reopen this tile through the reopen control; with `continues` a Claude continuation follows.
        case reopen(SessionID, continues: Bool)
        /// Continue the running Claude tile's goal through `sendToClaudeWhenReady`.
        case continueGoal(SessionID)
        /// Wake an idle Claude lead (also from its sleep) and name its open work (`CockpitStallGuard+Leads`).
        case wakeLead(SessionID)
        /// Nothing here can solve it: an inbox entry with reason and action.
        case report
    }

    /// What a sweep sees of a visible tile with an open goal.
    struct Tile: Equatable, Sendable {
        var id: SessionID
        var label: String
        var projectID: ProjectID
        var isClaude = true
        var running = false
        var busy = false
        var waitsForUser = false
        var lastActivity: Date?
        /// The user's or a scope's stop, the user's own process stop: not the watchdog's to lift.
        var stop: String?
        /// The account cannot carry work (0 %, refused credit): the limit switch's case.
        var accountEmpty: String?
        /// Another path owns this tile right now, e.g. the limited-goal resume waiting for its backoff.
        var ownedBy: String?
        /// Since when the Cockpit's MCP server is lost and the reconnects did not mend it.
        var toolsLostSince: Date?
        /// A goal still running in rounds that cannot meet it (`CockpitStallGuardGoalLoop`), unpaused.
        var goalLoop: CockpitStallGuardGoalLoop?
        /// Paused by the Cockpit (TC#52): only lost tools or a goal that kept running count.
        var pausedByCockpit = false
    }

    /// A delegation receipt as far as the sweep needs it.
    struct Delegation: Equatable, Sendable {
        enum State: Equatable, Sendable { case forwarded, started }
        var id: String
        var state: State
        var label: String
        var projectID: ProjectID?
        /// The receipt's last change, or the worker's later activity.
        var lastActivity: Date
        /// Forwarded: why the project's lead cannot take it (nil while it can).
        var leadBlocker: String?
        /// Forwarded: the lead tile, when only its process is missing and it may be reopened.
        var reopenableLead: SessionID?
        /// Started: the worker tile and whether its process runs.
        var worker: SessionID?
        var workerRunning = true
        /// Started: why the worker cannot simply be reopened (closed tile, stop, empty account).
        var workerBlocker: String?
    }

    struct Finding: Equatable, Sendable {
        var kind: Kind
        /// The session or delegation the finding is about.
        var subject: String
        /// One stall: the subject at its last activity. A new activity is a new episode.
        var episode: Date
        var label: String
        var projectID: ProjectID?
        var sessionID: SessionID?
        var reason: String
        var action: String
        var remedy: Remedy

        /// Ledger key: one action per subject and episode.
        var key: String {
            "\(kind.rawValue)|\(subject)|\(Int(episode.timeIntervalSince1970))"
        }

        /// Inbox entry per subject, updated in place and resolved once the subject moves again.
        var eventID: String {
            CockpitStallGuard.eventPrefix + subject
        }
    }

    nonisolated static let eventPrefix = "stall-guard|"

    /// Every stall of this sweep. `acted` holds the keys of episodes the watchdog already acted on: those
    /// are reported instead, the first action had no effect. Time the Mac slept (`asleep`) is no idle time;
    /// the episode stays the subject's last activity, so a sleep never starts a new one.
    static func assess(
        tiles: [Tile], delegations: [Delegation], leads: [Lead] = [], acted: Set<String>, now: Date,
        idleLimit: TimeInterval, asleep: [DateInterval] = [],
    ) -> [Finding] {
        var findings = tiles.compactMap { assess($0, now: now, idleLimit: idleLimit, asleep: asleep) }
        let goalTiles = Set(tiles.map(\.id))
        // A lead with an open goal of its own is already a tile of this sweep.
        findings += leads.filter { !goalTiles.contains($0.id) }
            .compactMap { assess($0, now: now, idleLimit: idleLimit, asleep: asleep) }
        let tileSessions = Set(findings.compactMap(\.sessionID).map(\.rawValue.uuidString))
        findings += delegations.compactMap { assess($0, now: now, idleLimit: idleLimit, asleep: asleep) }
            // A worker already found as a tile is one stall, not two.
            .filter { $0.sessionID.map { !tileSessions.contains($0.rawValue.uuidString) } ?? true }
        return findings.map { finding in
            guard finding.remedy != .report, acted.contains(finding.key) else { return finding }
            var reported = finding
            reported.remedy = .report
            reported.reason += " " + String(
                localized: "Der Wächter hat es schon einmal angestoßen, ohne Wirkung.", bundle: .main,
            )
            return reported
        }
    }
}

extension CockpitStallGuard {
    static func assess(_ tile: Tile, now: Date, idleLimit: TimeInterval, asleep: [DateInterval] = []) -> Finding? {
        if let finding = assessLoopOrTools(tile) {
            return finding
        }
        guard !tile.pausedByCockpit, !tile.busy, !tile.waitsForUser, let last = tile.lastActivity,
              awake(from: last, to: now, asleep: asleep) >= idleLimit else { return nil }
        var finding = Finding(
            kind: tile.running ? .idleGoal : .closedGoal, subject: tile.id.rawValue.uuidString, episode: last,
            label: tile.label, projectID: tile.projectID, sessionID: tile.id,
            reason: String(localized: "Offenes Ziel, ohne Aktivität seit \(stamp(last)).", bundle: .main),
            action: "", remedy: .report,
        )
        if let stop = tile.stop {
            (finding.kind, finding.reason) = (.stoppedGoal, finding.reason + " " + stop)
            finding.action = String(localized: "Stopp aufheben oder das Ziel beenden.", bundle: .main)
        } else if let empty = tile.accountEmpty {
            (finding.kind, finding.reason) = (.emptyAccount, finding.reason + " " + empty)
            // Only a credit account is topped up; a used-up subscription quota waits for its reset (#119).
            let resets = String(
                localized: "Reset abwarten oder über „Modell/Anbieter wechseln …“ umstellen.", bundle: .main,
            )
            let topUp = String(
                localized: "Guthaben aufladen oder über „Modell/Anbieter wechseln …“ umstellen.", bundle: .main,
            )
            finding.action = empty == quotaExhausted ? resets : topUp
        } else if let owner = tile.ownedBy {
            (finding.kind, finding.reason) = (.ownedElsewhere, finding.reason + " " + owner)
            finding.action = String(localized: "Kachel öffnen und den Stand prüfen.", bundle: .main)
        } else if !tile.running {
            finding.remedy = .reopen(tile.id, continues: tile.isClaude)
        } else if tile.isClaude {
            finding.remedy = .continueGoal(tile.id)
        } else {
            finding.action = String(
                localized: "Kachel öffnen und das Ziel fortsetzen oder beenden.", bundle: .main,
            )
        }
        return finding
    }

    /// The empty-account reason of a used-up quota, the one case only a reset (not a top-up) helps.
    static var quotaExhausted: String {
        String(
            localized: "Das Kontingent des Kontos ist erschöpft (0 %) und der Limitwechsel fand kein Ziel.",
            bundle: .main,
        )
    }

    /// A fixed time, so an unchanged stall leaves its inbox entry unchanged from sweep to sweep.
    static func stamp(_ date: Date) -> String {
        date.formatted(.dateTime.day(.twoDigits).month(.twoDigits).hour().minute().locale(Locale(identifier: "de_DE")))
    }

    static func assess(
        _ delegation: Delegation, now: Date, idleLimit: TimeInterval, asleep: [DateInterval] = [],
    ) -> Finding? {
        guard awake(from: delegation.lastActivity, to: now, asleep: asleep) >= idleLimit else { return nil }
        let since = stamp(delegation.lastActivity)
        switch delegation.state {
        case .forwarded:
            guard let blocker = delegation.leadBlocker else { return nil }
            return Finding(
                kind: .forwardedWithoutLead, subject: delegation.id, episode: delegation.lastActivity,
                label: delegation.label, projectID: delegation.projectID, sessionID: nil,
                reason: String(
                    localized: "Weitergeleitete Delegation seit \(since) ohne arbeitsfähigen Lead: \(blocker).",
                    bundle: .main,
                ),
                action: String(
                    localized: "Lead starten bzw. sein Konto umstellen oder die Delegation neu vergeben.",
                    bundle: .main,
                ),
                remedy: delegation.reopenableLead.map { .reopen($0, continues: false) } ?? .report,
            )
        case .started:
            guard let worker = delegation.worker, !delegation.workerRunning else { return nil }
            let blocker = delegation.workerBlocker.map { " " + $0 } ?? ""
            return Finding(
                kind: .startedWithoutProcess, subject: delegation.id, episode: delegation.lastActivity,
                label: delegation.label, projectID: delegation.projectID, sessionID: worker,
                reason: String(
                    localized: "Delegation „gestartet“, der Worker läuft seit \(since) nicht.\(blocker)",
                    bundle: .main,
                ),
                action: String(localized: "Worker-Kachel öffnen oder die Delegation beenden.", bundle: .main),
                remedy: delegation.workerBlocker == nil ? .reopen(worker, continues: false) : .report,
            )
        }
    }
}
