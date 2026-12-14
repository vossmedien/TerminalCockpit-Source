import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature

/// What still holds a finished worker's tile, as one plain reason: "Schutzbedingung" never told the user
/// which of a dozen conditions it was. A rejected or uncertain delivery stays a record for good, so
/// only a delivery that can still change anything may hold a worker that already reported.
extension CockpitFinishedWorkerClosure {
    /// After this long an unresolved delivery no longer holds a reported worker.
    static let settledDelivery: TimeInterval = 15 * 60

    /// Waiting or sending input always holds. A typed or unclear delivery (recovery never replays it) and
    /// a goal nobody can observe (an OpenCode goal lives in its plugin) hold until the worker's report
    /// overtook them or, when they came after it, for the settling time.
    static func deliveryHolds(_ receipt: NativeInstructionReceipt, reportedAt: Date?, now: Date) -> Bool {
        if [.waiting, .sending].contains(receipt.phase) {
            return true
        }
        guard [.submitted, .unknown].contains(receipt.phase) || receipt.needsGoalObservation else { return false }
        guard let reportedAt else { return true }
        return receipt.queuedAt >= reportedAt && now.timeIntervalSince(receipt.updatedAt) < settledDelivery
    }

    /// The first protected input of the tile; nil when none. `reportedAt` is the worker's report, by
    /// default its link's.
    @MainActor static func protectedInputHold(
        _ session: WorkspaceSession, stopped: Bool, scopeStopped: Bool, userPaused: Bool,
        queuedInputs: [CockpitQueuedInput]?, receipts: [NativeInstructionReceipt], reportedAt: Date? = nil,
        now: Date = Date(),
    ) -> String? {
        let reportedAt = reportedAt ?? CockpitWorkerLinks.shared.links[session.id]?.reportedAt
        if stopped {
            return "Cockpit ist gestoppt"
        }
        if scopeStopped {
            return "Projekt oder Session ist gestoppt"
        }
        if userPaused {
            return "Ziel ist vom Nutzer pausiert"
        }
        if queuedInputs?.isEmpty == false {
            return "Eingabe wartet auf Zustellung"
        }
        if CockpitChatDraftStore.hasDraft(session: session.id, account: session.accountID) {
            return "ungesendete Eingabe in der Kachel"
        }
        let open = receipts.contains {
            $0.target.sessionID == session.id && deliveryHolds($0, reportedAt: reportedAt, now: now)
        }
        return open ? "Zustellung an den Worker offen" : nil
    }

    @MainActor static func permitsProtectedInput(
        _ session: WorkspaceSession, stopped: Bool, scopeStopped: Bool, userPaused: Bool,
        queuedInputs: [CockpitQueuedInput]?, receipts: [NativeInstructionReceipt],
    ) -> Bool {
        protectedInputHold(
            session, stopped: stopped, scopeStopped: scopeStopped, userPaused: userPaused,
            queuedInputs: queuedInputs, receipts: receipts,
        ) == nil
    }

    /// A tile counts as in focus only while the app shows it: left selected in the background it held for good.
    static func holdsFocus(id: SessionID, selected: UUID?, focused: UUID?, appearsActive: Bool) -> Bool {
        appearsActive && (selected == id.rawValue || focused == id.rawValue)
    }

    /// An external worker's report needs no lead decision where no package exists: the reason `invalid`
    /// (a bound lead without a task) stays true for good, and the integration is its acceptance. An open
    /// package still holds, and so does a report file that is still being delivered.
    static func externalReportSettled(_ session: SessionID, in observation: DelegationCompletionObservation?) -> Bool {
        guard let observation else { return false }
        let own = (observation.handbacks + observation.settledHandbacks).filter {
            $0.origin.identity.sessionID == session
        }
        let returned = observation.reportedReceipts.filter { $0.sessionID == session.rawValue.uuidString }
        return !returned.isEmpty && own.allSatisfy(\.deliveryComplete) && !observation.reports.contains { report in
            returned.contains { $0.id == report.delegationID }
        }
    }
}

extension CockpitRootView {
    func tileHoldsUserFocus(_ id: SessionID) -> Bool {
        CockpitFinishedWorkerClosure.holdsFocus(
            id: id, selected: selectedSessionID, focused: focusedSessionID, appearsActive: appearsActive,
        )
    }

    /// A stopped lead takes no report: the dashboard lead's was rejected and the result reached nobody
    /// (31.10.2026). A closed Claude lead does, its report starts it (ADR 0055 point 1); only a Codex
    /// lead needs its open tile. A lead its account holds or its provider refuses cannot answer, so
    /// the coordinator takes the report (point 21).
    func projectLeadIsReachable(_ project: ProjectID) -> Bool {
        projectLeadAbsence(project) == nil
    }

    /// Why the project's lead cannot take a report; nil when it can. A project without any lead is no
    /// outage: "Projekt-Lead gerade nicht erreichbar" for it was a false alarm (TC#61).
    func projectLeadAbsence(_ project: ProjectID) -> ProjectLeadAbsence? {
        guard let binding = orchestration?.projectLead(for: project), let lead = projectLeadSession(binding) else {
            return switch orchestration?.projectLeadPresence(for: project) {
            case .some(false): .noLead
            case .some(true): .missingTile
            case .none: .unloaded
            }
        }
        return Self.leadAbsence(
            stopped: scopeStopped(lead), refused: leadCreditRefused(lead),
            visible: workspaceTiles.isVisible(lead.id), claude: lead.isClaudeSession,
            held: leadAccountHold(lead) != nil,
        )
    }

    nonisolated static func leadTakesReport(
        stopped: Bool, refused: Bool, visible: Bool, claude: Bool, held: Bool,
    ) -> Bool {
        leadAbsence(stopped: stopped, refused: refused, visible: visible, claude: claude, held: held) == nil
    }

    nonisolated static func leadAbsence(
        stopped: Bool, refused: Bool, visible: Bool, claude: Bool, held: Bool,
    ) -> ProjectLeadAbsence? {
        if stopped {
            return .stopped
        }
        if refused {
            return .refused
        }
        if visible || (claude && !held) {
            return nil
        }
        return claude ? .held : .hidden
    }

    /// Shared preflight for the existing quiet/project-completion callers and the worker effect.
    func mayCloseFinishedWorker(
        _ session: WorkspaceSession, link: WorkerLink?, holdingTypingLock: Bool = false, status: SessionStatus? = nil,
        acceptedChildren: Set<SessionID> = [], allowsFocusedCompletion: Bool = false,
    ) -> Bool {
        finishedWorkerHold(
            session, link: link, holdingTypingLock: holdingTypingLock, status: status,
            acceptedChildren: acceptedChildren, allowsFocusedCompletion: allowsFocusedCompletion,
        ) == nil
    }

    /// The first reason the tile stays; nil when it may close. `externalReportedAt`: an external
    /// agent's worker, whose integration replaces the lead's decision.
    func finishedWorkerHold(
        _ session: WorkspaceSession, link: WorkerLink?, holdingTypingLock: Bool = false, status: SessionStatus? = nil,
        acceptedChildren: Set<SessionID> = [], allowsFocusedCompletion: Bool = false, externalReportedAt: Date? = nil,
    ) -> String? {
        let status = status ?? sessionStatus(for: session)
        let isWorker = link != nil || externalReportedAt != nil
        let inFocus = isWorker ? tileHoldsUserFocus(session.id)
            : selectedSessionID == session.id.rawValue || focusedSessionID == session.id.rawValue
        if let hold = CockpitFinishedWorkerClosure.protectedInputHold(
            session, stopped: CockpitGlobalStopPolicy.shared.isStopped, scopeStopped: scopeStopped(session),
            userPaused: userPausedGoal(session), queuedInputs: CockpitWorkerLinks.shared.queuedInputs[session.id],
            receipts: NativeInstructionJournal.shared.records.values.map(\.receipt), reportedAt: externalReportedAt,
        ) {
            return hold
        }
        let handedBack = CockpitLeadHandbackObservation.permitsClosure(session.id)
            || CockpitFinishedWorkerClosure.acceptedPresentation(session) != nil
            || (externalReportedAt != nil && CockpitFinishedWorkerClosure.externalReportSettled(
                session.id, in: CockpitLeadHandbackObservation.snapshot,
            ))
        guard handedBack else { return "Rückgabe an den Lead offen" }
        guard workspaceTiles.isVisible(session.id), [.done, .ready, .stopped].contains(status) else {
            return "Status \(status.title)"
        }
        if !allowsFocusedCompletion, inFocus {
            return "Kachel ist ausgewählt oder fokussiert"
        }
        if allowsFocusedCompletion, !CockpitFinishedWorkerClosure.inputSettled(
            link, lastInput: lastWorkerInput(session.id),
            delay: (orchestration?.state.settings ?? .init()).workerCloseDelay, now: Date(),
        ) {
            return "Eingabe nach dem Bericht; Schließfrist läuft"
        }
        return finishedWorkerLiveHold(
            session, link: link, holdingTypingLock: holdingTypingLock, acceptedChildren: acceptedChildren,
        )
    }

    private func finishedWorkerLiveHold(
        _ session: WorkspaceSession, link: WorkerLink?, holdingTypingLock: Bool, acceptedChildren: Set<SessionID>,
    ) -> String? {
        if let hold = workerInputHold(session.id) {
            return hold
        }
        if orchestration?.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id) != .nonLead {
            return "Projektlead wird nie automatisch geschlossen"
        }
        if isReopenedWorkerProtected(session, link: link) {
            return "vom Nutzer wieder geöffnet"
        }
        if !holdingTypingLock, CockpitTypingLock.isHeld(session.id) {
            return "Eingabe läuft"
        }
        if CockpitFinishedWorkerClosure.hasOpenChildren(
            session.id, links: CockpitWorkerLinks.shared.links, acceptedWorkers: acceptedChildren,
        ) {
            return "eigene Worker sind noch offen"
        }
        if waitsForUser(session.id) || CockpitWorkerLinks.shared.approvals.contains(where: {
            $0.requester == session.id
        }) {
            return "offene Frage oder Freigabe"
        }
        return CockpitSessionInputs.isDeliveringGoal(session.id) ? "Ziel wird zugestellt" : nil
    }
}

/// Why a project's lead takes no report, in the words the worker's tile and receipt show.
enum ProjectLeadAbsence: Equatable {
    /// The project has no lead at all; nothing is down.
    case noLead
    /// A lead is bound, but its tile is not there.
    case missingTile
    /// The lead bindings are not loaded yet: nothing is known to be down.
    case unloaded
    case stopped, refused, hidden, held

    var isOutage: Bool {
        self != .noLead && self != .unloaded
    }

    var label: String {
        switch self {
        case .noLead: String(localized: "kein Projekt-Lead angelegt", bundle: .main)
        case .missingTile: String(localized: "Projekt-Lead-Kachel nicht geöffnet", bundle: .main)
        case .unloaded: String(localized: "Projekt-Lead-Zuordnung noch nicht geladen", bundle: .main)
        case .stopped: String(localized: "Projekt-Lead gestoppt oder pausiert", bundle: .main)
        case .refused: String(localized: "Projekt-Lead ohne Guthaben", bundle: .main)
        case .hidden: String(localized: "Projekt-Lead ausgeblendet", bundle: .main)
        case .held: String(localized: "Projekt-Lead vom Konto gehalten", bundle: .main)
        }
    }
}
