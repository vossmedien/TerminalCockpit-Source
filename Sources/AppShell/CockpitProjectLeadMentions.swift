import CoreDomain
import Foundation

extension CockpitRootView {
    /// Uses the existing Return hold before it clears typed provenance. No lead is created or substituted.
    func projectLeadMentionRestriction(sessionID: SessionID, typed: String) -> String? {
        guard SessionOrchestratorMention.split(typed)?.recipient == .projectLead else { return nil }
        let reason: String? = if let source = windowRegistry.hotSession(for: sessionID),
                                 source.threadID?.isEmpty == false,
                                 runtimeStore.runtime(for: source.id)?.lifecycle.isRunning == true {
            if scopeStopped(source) || CockpitNativeThreadMutation.isInProgress(source.id) {
                "Die Quellsession ist angehalten oder wird gewechselt; die Nachricht bleibt in der Eingabe."
            } else if let binding = orchestration?.projectLead(for: source.projectID),
                      let lead = projectLeadSession(binding) {
                if scopeStopped(lead) {
                    "Entwurf bleibt erhalten. Zum Senden den Originalthread fortsetzen."
                } else if CockpitNativeThreadMutation.isInProgress(lead.id) {
                    "Der Projekt-Lead wird gewechselt; die Nachricht bleibt in der Eingabe."
                } else {
                    nil
                }
            } else {
                "Kein gebundener Original-Lead für dieses Projekt; die Nachricht bleibt in der Eingabe."
            }
        } else {
            "Die ursprüngliche Quellsession ist nicht gebunden; die Nachricht bleibt in der Eingabe."
        }
        if let reason {
            projectNotice = ProjectNotice(title: String(localized: "Projekt-Lead", bundle: .main), message: reason)
        }
        return reason
    }

    func handleProjectLeadMention(sessionID: SessionID, mention: SessionOrchestratorMention) {
        guard mention.typedByUser, projectLeadMentionRestriction(sessionID: sessionID, typed: mention.fullText) == nil,
              let source = windowRegistry.hotSession(for: sessionID),
              let lifecycle = runtimeStore.runtime(for: source.id)?.lifecycle else { return }
        guard let binding = mention.projectLeadBinding,
              binding == orchestration?.projectLead(for: source.projectID),
              mention.sourceBinding == RuntimeSwitchSourceBinding(source) else {
            projectNotice = ProjectNotice(
                title: String(localized: "Projekt-Lead", bundle: .main),
                message: "Die Quell- oder Lead-Bindung wurde geändert; nichts gesendet.\n\n"
                    + mention.fullText,
            )
            return
        }
        let sourceBinding = RuntimeSwitchSourceBinding(source)
        let requestID = UUID()
        do {
            if !mention.inputAlreadyCleared {
                try lifecycle.send(Data(repeating: 0x7F, count: mention.typedTail ?? 0))
            }
        } catch {
            projectNotice = ProjectNotice(
                title: String(localized: "Projekt-Lead", bundle: .main),
                message: error.localizedDescription + "\n\n" + mention.fullText,
            )
            return
        }
        if !mention.sessionPart.isEmpty {
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                if windowRegistry.hotSession(for: source.id).map(RuntimeSwitchSourceBinding.init)
                    == sourceBinding, !scopeStopped(source) {
                    try? lifecycle.send(Data("\r".utf8))
                }
            }
        }
        Task {
            await deliverProjectLeadMention(mention, from: source, binding: binding, requestID: requestID)
        }
    }

    private func deliverProjectLeadMention(
        _ mention: SessionOrchestratorMention, from source: WorkspaceSession,
        binding: ProjectLeadBinding, requestID: UUID,
    ) async {
        guard windowRegistry.hotSession(for: source.id).map(RuntimeSwitchSourceBinding.init)
            == mention.sourceBinding, !scopeStopped(source), CockpitGlobalStopPolicy.shared.workPermit() != nil else {
            projectNotice = ProjectNotice(
                title: String(localized: "Projekt-Lead", bundle: .main),
                message: "Die Quellsession wurde geändert; nichts gesendet.\n\n" + mention.fullText,
            )
            return
        }
        // The native journal owns retries/recovery; the exact historical source remains in the message.
        let text = Self.projectLeadMentionText(mention.orchestratorPart, from: source)
        let outcome = await sendProjectLeadMessage(text, binding: binding, requestID: requestID)
        projectNotice = ProjectNotice(
            title: String(localized: "Projekt-Lead", bundle: .main),
            message: Self.projectLeadMentionOutcome(outcome) + "\n\n" + mention.fullText,
        )
    }

    static func projectLeadMentionText(_ request: String, from source: WorkspaceSession) -> String {
        """
        Direkte Nachricht des Nutzers an den gebundenen Projekt-Lead (@l).
        Quellprojekt: \(source.project) [\(source.projectID.rawValue.uuidString)]
        Quellsession: \(source.session) [\(source.id.rawValue.uuidString)]
        Quellthread: \(source.threadID ?? "nicht gebunden")
        Quellaccount: \(source.accountID.rawValue.uuidString)
        Verlaufaccount: \(source.effectiveHistoryAccountID.rawValue.uuidString)
        Quellarbeitsverzeichnis: \(source.path)

        \(request)
        """
    }

    private static func projectLeadMentionOutcome(_ outcome: UserInstructionOutcome) -> String {
        switch outcome {
        case .delivered: "An den Projekt-Lead zugestellt."
        case .waitingForFreeInput: "Nachricht für den Original-Lead vorgemerkt."
        case .awaitingAcceptance: "Nachricht an den Projekt-Lead gesendet; Annahme noch offen."
        case let .deliveryUnclear(receipt, detail): "\(detail) Receipt: \(receipt.uuidString)"
        case let .failed(detail): detail
        }
    }
}
