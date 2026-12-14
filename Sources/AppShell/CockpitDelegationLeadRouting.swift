import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    /// Work inside a project with a running lead is the lead's to plan: a delegation of another session
    /// of that project goes to the lead as a note with the full request beside it, not to the
    /// coordinator. The lead's own requests and requests naming another project keep the usual path.
    func forwardsDelegationToProjectLead(_ request: DelegationRequest, requester: WorkspaceSession) async -> Bool {
        guard request.targetProject == nil, request.externalAgentID == nil,
              let lead = runningProjectLead(of: requester.projectID), lead.id != requester.id else { return false }
        let inbox = DelegationInbox.standard
        let file = inbox.directory.appendingPathComponent("forwarded-\(request.id).md")
        let noteRequest = SessionNoteRequest(
            senderID: requester.id.rawValue.uuidString, targetID: lead.id.rawValue.uuidString,
            text: Self.forwardedDelegationNote(request.id, from: requester.session, file: file.path),
            hints: .init(
                sessionID: requester.id.rawValue.uuidString, processAncestors: [],
                accountID: requester.accountID.rawValue.uuidString, workingDirectory: requester.path,
            ),
        )
        let text = Self.forwardedDelegationText(request)
        let written = await Task.detached(priority: .utility) {
            do {
                try Data(text.utf8).write(to: file, options: [.atomic])
                try inbox.submit(noteRequest)
                return true
            } catch {
                return false
            }
        }.value
        // Without the note the coordinator keeps the request rather than losing it.
        guard written else { return false }
        CockpitOrchestrationLog.logger.notice(
            "delegation \(request.id, privacy: .public) forwarded to project lead \(lead.id.rawValue, privacy: .public)",
        )
        let forwarded = String(localized: "An den Projekt-Lead \(lead.session) weitergeleitet.", bundle: .main)
        settleDelegationReceipt(request.id, state: .forwarded, reason: forwarded)
        CockpitWorkerLinks.shared.queue(
            String(
                localized: """
                [Cockpit] Deine Delegation \(request.id) ging an den Projekt-Lead \(lead.session); er entscheidet \
                und startet die Arbeit. Arbeite an deinem Teil weiter.
                """,
                bundle: .main,
            ),
            for: requester.id, sender: .cockpit,
        )
        return true
    }

    private static func forwardedDelegationNote(_ id: String, from requester: String, file: String) -> String {
        String(
            localized: """
            Delegationswunsch \(id) von \(requester) in deinem Projekt. Als Projekt-Lead entscheidest du: \
            selbst erledigen, per cockpit_delegate an einen Worker geben oder ablehnen. Vollständiger Auftrag: \(file)
            """,
            bundle: .main,
        )
    }

    /// The lead plans and binds the forwarded work itself, so every execution and contract field
    /// the requester set travels along; a named account or check budget must not be dropped.
    static func forwardedDelegationText(_ request: DelegationRequest) -> String {
        let fields: [(String, String?)] = [
            ("Anbieter", request.provider), ("Konto", request.account), ("Goal", request.goal),
            ("Begründung", request.reason),
            ("Abnahme", request.contract?.acceptanceCriteria.joined(separator: "; ")),
            ("Eigene Dateien", request.contract?.ownedFiles.joined(separator: ", ")),
            ("Nicht-Ziele", request.contract?.nonGoals.joined(separator: "; ")),
            ("Prüfbudget", request.contract?.checkBudget),
            ("Stop-Bedingung", request.contract?.stopCondition),
        ]
        let lines = fields.compactMap { label, value in
            value.flatMap { $0.isEmpty ? nil : "\(label): \($0)" }
        }
        return lines.isEmpty ? request.task : request.task + "\n\n" + lines.joined(separator: "\n")
    }

    func runningProjectLead(of project: ProjectID) -> WorkspaceSession? {
        guard let binding = orchestration?.state.settings.projectLeads?.first(where: { $0.projectID == project })
        else { return nil }
        return workspaceSessions.first {
            $0.id == binding.sessionID && runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
        }
    }
}
