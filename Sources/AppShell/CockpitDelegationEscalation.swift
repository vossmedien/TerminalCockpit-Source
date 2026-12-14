import CockpitInboxFeature
import CoreDomain
import Foundation
import InstructionFeature
import ProjectFeature

/// A lead's further delegation in a line that already failed twice in one class. The rule lives in
/// ProjectFeature (`DelegationEscalation`); this applies it at `cockpit_delegate` before routing.
struct LeadLineEscalation: Equatable {
    var request: DelegationRequest
    /// Shown in the worker's brief and the receipt's routing note; nil without escalation.
    var note: String?

    var isEscalated: Bool {
        note != nil
    }
}

enum DelegationEscalationError: LocalizedError, Equatable {
    /// `holder`: who gave the predecessor, when known (TC#170); the refusal itself stays.
    case foreignPredecessor(String, holder: String? = nil)
    case highestClass(line: String, rounds: Int)

    var errorDescription: String? {
        switch self {
        case let .foreignPredecessor(id, holder):
            String(localized: """
            Nicht gestartet: continues=\(id) ist keine Delegation dieses Leads. Nur eigene frühere \
            Delegationen bilden eine Auftragslinie.
            """, bundle: .main) + (holder.map { " Erteilt hat sie \($0); Weg: eine Notiz an den Auftraggeber." } ?? "")
        case let .highestClass(line, rounds):
            String(localized: """
            Nicht gestartet: Die Auftragslinie \(line) hatte \(rounds)× changesRequested in der höchsten \
            Aufgabenklasse demanding. Eine automatische Anhebung ist nicht möglich; zuerst klären, ob es an \
            Anforderung, Test oder Umsetzung liegt, und den Nutzer bei einer Anforderungsfrage fragen. Auswege: \
            ein Mitglied der Linie nach Prüfung annehmen (accepted setzt die Runden zurück) oder den Auftrag \
            neu zuschneiden und ohne continues als neue Delegation starten.
            """, bundle: .main)
        }
    }
}

extension CockpitRootView {
    /// The refusal names who gave the foreign predecessor (TC#170): its receipt's requester, else the linked
    /// worker's parent.
    static func foreignPredecessor(
        _ id: String, parent: SessionID?, inbox: DelegationInbox,
    ) async -> DelegationEscalationError {
        let holder = await Task.detached(priority: .utility) { inbox.externalReceipt(id: id)?.holder }.value
        return .foreignPredecessor(id, holder: holder ?? parent.map { "die Session \($0.rawValue.uuidString)" })
    }

    /// Joins `request` to the line it continues and raises its class when the rule says so. A retry of
    /// the same request reuses the escalation already recorded for it.
    func applyLineEscalation(_ request: DelegationRequest, lead: WorkspaceSession) async throws -> LeadLineEscalation {
        guard let predecessor = request.continues else { return .init(request: request) }
        let inbox = DelegationInbox.standard
        let observation = try? await inbox.completionObservation()
        let ownership = delegationLineOwnership(lead)
        // The line's handbacks: this lead's, and after a lead change those of the project's earlier leads.
        let handbacks = ((observation?.handbacks ?? []) + (observation?.settledHandbacks ?? [])).filter {
            $0.lead.identity.sessionID == lead.id
                || ownership.isBoundLead && $0.lead.identity.projectID == lead.projectID
        }
        // Also an external agent's receipt: its line may have been handed to this lead (TC#385).
        let receipt = await Task.detached(priority: .utility) { inbox.externalReceipt(id: predecessor) }.value
        let parent = CockpitWorkerLinks.shared.links.values.first { $0.delegationID == predecessor }?.parent
        guard ownership.owns(
            predecessor, linkedParent: parent, handbacks: handbacks, receipt: receipt, isWorker: isWorkerTile,
        ) else {
            throw await Self.foreignPredecessor(predecessor, parent: parent, inbox: inbox)
        }
        let id = request.id
        let line = try await Task.detached(priority: .utility) {
            try inbox.prospectiveLine(for: id, after: predecessor)
        }.value
        if let brief = line.member(id)?.escalation {
            return Self.raised(request, brief: brief, rounds: line.changesRequested(in: brief.fromClass))
        }
        switch DelegationEscalation.decide(line, requested: Self.requestedClass(request)) {
        case .none:
            _ = try await Task.detached(priority: .utility) {
                try inbox.joinDelegationLine(id, after: predecessor)
            }.value
            return .init(request: request)
        case let .refuse(taskClass):
            // Nothing is written: a refused delegation neither joins the line nor extends its retention.
            throw DelegationEscalationError.highestClass(line: line.root, rounds: line.changesRequested(in: taskClass))
        case let .raise(from, to):
            let brief = DelegationEscalationBrief.from(line: line, handbacks: handbacks, from: from, to: to)
            try await Task.detached(priority: .utility) {
                try inbox.joinDelegationLine(id, after: predecessor)
                try inbox.noteLineEscalation(id: id, brief: brief)
            }.value
            let entry = "delegation \(id) escalated \(from.rawValue) → \(to.rawValue) in line \(line.root)"
            CockpitOrchestrationLog.logger.notice("\(entry, privacy: .public)")
            return Self.raised(request, brief: brief, rounds: line.changesRequested(in: from))
        }
    }

    /// The class the lead asked for: its `task_class`, else the class its explicit effort implies.
    static func requestedClass(_ request: DelegationRequest) -> DelegationTaskClass? {
        request.taskClass ?? (request.model != nil || request.reasoning != nil
            ? DelegationEscalation.inferredClass(reasoning: request.reasoning) : nil)
    }

    /// The line's class (max of floor and request) replaces Jev's and the lead's class. An explicit
    /// model with `model_reason` (TC#285) stays even when escalated; an explicit effort stays only when
    /// it already reaches the escalated class, otherwise the effort is replaced.
    static func raised(_ request: DelegationRequest, brief: DelegationEscalationBrief, rounds: Int)
        -> LeadLineEscalation {
        var raised = request
        let explicit = request.model != nil || request.reasoning != nil
        let justifiedModel = request.model != nil
            && !(request.modelReason?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let effortReachesFloor = DelegationEscalation.rank(
            DelegationEscalation.inferredClass(reasoning: request.reasoning),
        ) >= DelegationEscalation.rank(brief.toClass)
        let keepsModel = explicit && (justifiedModel || effortReachesFloor)
        raised.taskClass = brief.toClass
        if !keepsModel {
            raised.model = nil
        }
        if !effortReachesFloor {
            raised.reasoning = nil
        }
        let note = "Eskaliert vom Cockpit: Auftragslinie mit \(rounds)× offenen changesRequested in "
            + "\(brief.fromClass.rawValue), Klasse \(brief.toClass.rawValue) erzwungen"
            + (explicit && !keepsModel ? "; explizites Modell/Denkstufe des Leads ersetzt." : ".")
        return .init(request: raised, note: note)
    }

    /// A higher Jev class than the floor still applies: the floor only ever raises (max of both).
    static func lifted(_ escalation: LeadLineEscalation, byJev jevClass: DelegationTaskClass?) -> DelegationRequest {
        var request = escalation.request
        if let jevClass, let floor = request.taskClass,
           DelegationEscalation.rank(jevClass) > DelegationEscalation.rank(floor) {
            request.taskClass = jevClass
        }
        return request
    }

    /// The escalation section of an escalated worker's brief; nil for every other delegation.
    nonisolated static func escalationContext(_ delegation: String) async -> String? {
        let inbox = DelegationInbox.standard
        return await Task.detached(priority: .utility) {
            guard let brief = inbox.delegationLine(containing: delegation)?.member(delegation)?.escalation else {
                return nil
            }
            return WorkerContextPack.escalationSection(.init(
                previousDelegation: brief.previousDelegation, fromClass: brief.fromClass.rawValue,
                toClass: brief.toClass.rawValue, reviewFinding: brief.reviewFinding,
                diffReference: brief.diffReference, testOutput: brief.testOutput,
            )) { data in
                CockpitRelayFence.shortRule + "\n"
                    + CockpitRelayFence.wrap(data, source: .report, seed: "escalation:" + delegation)
            }
        }.value
    }
}
