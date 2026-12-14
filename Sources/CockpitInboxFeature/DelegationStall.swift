import Foundation

/// What became of a delegation another one waits for, as `cockpit_delegation_status` shows it.
public struct DelegationDependencyStatus: Codable, Equatable, Sendable {
    public let id: String
    /// The receipt's state, or "missing" when no receipt exists.
    public let state: String
    /// The reported outcome (erfolg, fehler, zeitueberschreitung, abbruch), once reported.
    public let outcome: String?
    public let sessionID: String?
    public let detail: String?

    public init(id: String, receipt: ExternalDelegationReceipt?) {
        self.id = id
        state = receipt?.state.rawValue ?? "missing"
        outcome = receipt?.report?.outcome
        sessionID = receipt?.sessionID
        detail = receipt?.reason ?? receipt?.attention
    }
}

/// A delegation that does not move by itself, or ended without a result, for the coordinator and
/// `cockpit_tasks`: read from the receipts, never a second list.
public struct DelegationStall: Codable, Equatable, Sendable {
    public let delegationID: String
    public let state: String
    public let reason: String
    public let since: Date
    public let dependencies: [DelegationDependencyStatus]?
    public let projectID: String?
    public let sessionID: String?
    public let requesterSessionID: String?
    public let externalAgentID: String?
    public let workingDirectory: String
}

public extension ExternalDelegationReceipt {
    /// An unplanned request or a running start this old is overdue, not merely on its way.
    static let stallAge: TimeInterval = 10 * 60
    /// `ended` and `unknown` are final; after this they are history, not something to act on.
    static let endedVisibility: TimeInterval = 3 * 24 * 60 * 60

    /// Why a delegation that has not started yet waits while the app's launch hold stands, or nil
    /// when nothing is held. Under the hold no plan, start or wake runs; "Noch nicht eingeplant" hid
    /// that for 79 minutes after the crash of build 1984 (f1f3c535, 20.11.2026).
    static func launchHoldWait(_ state: LaunchHoldState?) -> String? {
        switch state {
        case .heldAwaitingDecision:
            "Startanhalt: Das Cockpit wartet nach seinem Start auf „Alles fortsetzen“; "
                + "danach startet der Auftrag von selbst"
        case .heldSafe:
            "Startanhalt: „Sicher öffnen“ ist aktiv; "
                + "wartende Arbeit startet nach „Wartende Arbeit fortsetzen“"
        case .released, nil:
            nil
        }
    }

    /// Why this delegation needs attention, or nil while it moves or has its result. `launchHold`: the
    /// app's published hold state (`launch-hold.json`); a held app names itself before any other wait.
    func stallReason(now: Date = Date(), launchHold: LaunchHoldState? = nil) -> String? {
        let age = now.timeIntervalSince(updatedAt)
        if let closed = stallClosedAt, closed >= updatedAt {
            return nil
        }
        if [.received, .approved].contains(state), let held = Self.launchHoldWait(launchHold) {
            return held
        }
        switch state {
        case .received:
            if let waitingFor {
                return waitingFor
            }
            if dependsOn?.isEmpty == false {
                return "Wartet auf Vorgänger: " + (dependsOn ?? []).joined(separator: ", ")
            }
            return age >= Self.stallAge ? "Noch nicht eingeplant" : nil
        case .approved:
            return hostWait ?? (age >= Self.stallAge ? "Start läuft ohne Ergebnis" : nil)
        case .started:
            // No session named: nothing can prove it running or gone, so it must not pass unseen.
            return attention ?? (sessionID == nil && age >= Self.stallAge ? "Läuft ohne zugeordnete Session" : nil)
        case .unknown, .ended:
            return age < Self.endedVisibility ? reason ?? "Ausgang ungeklärt" : nil
        case .failedStart:
            return age < Self.endedVisibility ? reason ?? "Startfehler" : nil
        case .declined, .reported, .forwarded:
            return nil
        }
    }
}

public extension DelegationInbox {
    func dependencyStatuses(of receipt: ExternalDelegationReceipt) -> [DelegationDependencyStatus] {
        (receipt.dependsOn ?? []).map { .init(id: $0, receipt: externalReceipt(id: $0)) }
    }

    /// The launch hold the app last published; nil without a readable status.
    var launchHoldState: LaunchHoldState? {
        LaunchHoldInbox(inbox: self).readStatus()?.state
    }

    /// Oldest first. Reads the receipts' cache, so call it off the main thread.
    func stalledDelegations(now: Date = Date()) -> [DelegationStall] {
        let held = launchHoldState
        return recentReceipts(limit: .max).compactMap { receipt -> DelegationStall? in
            guard let reason = receipt.stallReason(now: now, launchHold: held) else { return nil }
            let dependencies = dependencyStatuses(of: receipt)
            return DelegationStall(
                delegationID: receipt.id, state: receipt.state.rawValue, reason: reason, since: receipt.updatedAt,
                dependencies: dependencies.isEmpty ? nil : dependencies, projectID: receipt.projectID,
                sessionID: receipt.sessionID, requesterSessionID: receipt.requesterSessionID,
                externalAgentID: receipt.externalAgentID.isEmpty ? nil : receipt.externalAgentID,
                workingDirectory: receipt.workingDirectory,
            )
        }.sorted { $0.since < $1.since }
    }
}
