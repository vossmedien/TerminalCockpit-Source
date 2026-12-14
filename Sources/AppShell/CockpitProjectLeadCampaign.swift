import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

extension CockpitRootView {
    func beginProjectLeadCampaign(
        _ action: OrchestratorAction, context: inout ActionContext,
    ) async throws -> String {
        guard !context.forwardedProjectTask, let requestID = context.requestID,
              context.origin == nil, context.scheduledRun == nil,
              let message = directUserMessage(requestID),
              let task = action.task?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty,
              let names = action.projects, !names.isEmpty else {
            throw NativeControlError(
                "Projektlauf braucht eine direkte Nutzeranfrage, Auftrag und geordnete Projektliste.",
            )
        }
        let projects = try campaignProjects(named: names)
        context.forwardedProjectTask = true
        guard let controller = orchestration else { throw ProjectLeadCampaignError.unavailable }
        let campaign = try await controller.startProjectLeadCampaign(
            requestID: requestID, originalRequestText: message.text, task: task, projectIDs: projects.map(\.id),
        )
        try await dispatchCurrentProjectLeadCampaign(campaign)
        return "Projektlauf mit \(projects.count) Projekten vorgemerkt; zuerst \(projects[0].name) über den "
            + "Projekt-Lead."
    }

    /// A durable campaign may only be advanced by this app-owned cycle. It never re-evaluates a
    /// model response and never treats an absent receipt as a reason to start a replacement.
    /// Returns true while a campaign is active: it advances on native receipts, not only on inbox files.
    @discardableResult
    func runProjectLeadCampaignCycle() async -> Bool {
        guard automaticProjectLeadInventoryIsReady, !recoveryDecisionGate.holdsAutomaticWork,
              let controller = orchestration else { return true }
        await consumeProjectLeadCampaignResults()
        for campaign in controller.state.projectLeadCampaigns ?? [] where campaign.status == .active {
            guard let delivery = campaign.currentDelivery else {
                var completed = campaign
                completed.status = campaign.deliveries.contains(where: { $0.status == .parked })
                    ? .parked : .completed
                try? await controller.updateProjectLeadCampaign(completed)
                continue
            }
            if delivery.status == .pending {
                try? await dispatchCurrentProjectLeadCampaign(campaign)
                continue
            }
            await reconcileProjectLeadCampaign(campaign, delivery: delivery)
        }
        return (controller.state.projectLeadCampaigns ?? []).contains { $0.status == .active }
    }

    private func reconcileProjectLeadCampaign(
        _ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery,
    ) async {
        guard let intentID = delivery.instructionIntentID else {
            await park(campaign, delivery: delivery, detail: "Nativer Zustellbeleg fehlt; kein Ersatzstart.")
            return
        }
        guard let record = await campaignBriefRecord(campaign, delivery: delivery, intentID: intentID) else { return }
        let receipt = record.receipt
        guard receipt.target.projectID == delivery.projectID else {
            await park(campaign, delivery: delivery, detail: "Zustellbeleg gehört zu einem anderen Projekt.")
            return
        }
        if receipt.phase == .unknown || receipt.launchState == .unknown {
            await park(
                campaign,
                delivery: delivery,
                detail: "Lead-Start oder Zustellung ist ungeklärt; kein Folgestart.",
            )
            return
        }
        if await campaignTextWasRejected(receipt, delivery: delivery) {
            await park(campaign, delivery: delivery, detail: Self.campaignTextRejectedDetail)
            return
        }
        guard [.accepted, .resultSubmitted, .verified].contains(receipt.phase) else { return }
        if await followCampaignResultText(campaign, delivery: delivery) {
            return
        }
        guard let binding = delivery.binding ?? campaignLeadBinding(for: receipt),
              binding.projectID == delivery.projectID, validProjectLeadChat(binding),
              await campaignSectionIsBound(to: binding, brief: receipt, delivery: delivery) else { return }
        await reconcileBoundProjectLeadCampaign(campaign, delivery: delivery, binding: binding)
    }

    private func reconcileBoundProjectLeadCampaign(
        _ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery, binding: ProjectLeadBinding,
    ) async {
        if delivery.binding != binding {
            var updated = campaign
            guard let index = updated.deliveries.firstIndex(where: { $0.deliveryID == delivery.deliveryID })
            else { return }
            updated.deliveries[index].binding = binding
            updated.deliveries[index].resultInstructionID = delivery.resultInstructionID
                ?? ProjectLeadCampaign.resultInstructionID(deliveryID: delivery.deliveryID)
            try? await orchestration?.updateProjectLeadCampaign(updated)
            return
        }
        let resultID = (delivery.resultInstructionID ?? ProjectLeadCampaign
            .resultInstructionID(deliveryID: delivery.deliveryID))
        switch await campaignTextHolding(resultID.uuidString, projectID: delivery.projectID) {
        case .unreadable, .onItsWay, .lost:
            return
        case .unsent:
            break
        case let .at(resultRecord):
            guard resultRecord.receipt.projectLead == binding,
                  resultRecord.receipt.target.projectID == delivery.projectID,
                  resultRecord.receipt.target.sessionID == binding.sessionID,
                  resultRecord.receipt.target.accountID == binding.accountID else {
                let detail = "Ergebnisauftrag ist nicht mehr an den ursprünglichen Lead gebunden."
                await park(campaign, delivery: delivery, detail: detail)
                return
            }
            _ = await parkUnavailableProjectLead(campaign, delivery: delivery, binding: binding)
            return
        }
        let outcome = await sendProjectLeadMessage(
            projectLeadCampaignResultBrief(campaign: campaign, delivery: delivery, binding: binding),
            binding: binding, requestID: resultID,
        )
        if case let .failed(detail) = outcome {
            await park(campaign, delivery: delivery, detail: detail)
        } else {
            _ = await parkUnavailableProjectLead(campaign, delivery: delivery, binding: binding)
        }
    }

    static let campaignTextRejectedDetail = "Der Abschnitt wurde abgewiesen, bevor der Projekt-Lead ihn "
        + "annahm oder beantwortete; kein Folgestart. Bei Bedarf neu beauftragen."

    /// A refused campaign text parks the section; without this the delivery would wait forever for a
    /// receipt no lead can give. A text handed on to a new lead is no refusal (#17 option 1).
    private func campaignTextWasRejected(
        _ instruction: NativeInstructionReceipt, delivery: ProjectLeadCampaign.Delivery,
    ) async -> Bool {
        if instruction.phase == .rejected {
            return true
        }
        let resultID = delivery.currentResultInstructionID.uuidString
        return await campaignTextRecord(resultID, projectID: delivery.projectID)?.receipt.phase == .rejected
    }

    private func dispatchCurrentProjectLeadCampaign(
        _ campaign: ProjectLeadCampaign,
    ) async throws {
        guard let delivery = campaign.currentDelivery, delivery.status == .pending,
              let project = projectController.listedProjects.first(where: { $0.id == delivery.projectID }) else {
            throw ProjectLeadCampaignError.invalidProjects
        }
        let brief = projectLeadCampaignBrief(
            project: project, campaign: campaign, delivery: delivery,
        )
        let outcome = await sendAutomaticProjectLeadRequest(
            brief,
            projectID: project.id,
            requestID: delivery.deliveryID,
        )
        switch outcome {
        case let .failed(detail):
            await park(campaign, delivery: delivery, detail: detail)
        case let .deliveryUnclear(_, detail):
            await park(campaign, delivery: delivery, detail: detail)
        case .delivered, .waitingForFreeInput, .awaitingAcceptance:
            guard let controller = orchestration else { return }
            var updated = campaign
            guard let index = updated.deliveries.firstIndex(where: { $0.deliveryID == delivery.deliveryID })
            else { return }
            updated.deliveries[index].status = .dispatched
            updated.deliveries[index].instructionIntentID = campaignInstructionIntent(for: project, delivery: delivery)
            updated.deliveries[index].binding = campaignLeadBinding(for: project)
            try? await controller.updateProjectLeadCampaign(updated)
        }
    }

    private func campaignProjects(named names: [String]) throws -> [PersistedProject] {
        let listed = listedCampaignProjects()
        var projects: [PersistedProject] = []
        for name in names {
            if name == "*" {
                projects += listed.filter { candidate in !projects.contains { $0.id == candidate.id } }
                continue
            }
            let matches = listed.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            guard matches.count == 1, !projects.contains(where: { $0.id == matches[0].id }) else {
                throw ProjectLeadCampaignError.invalidProjects
            }
            projects.append(matches[0])
        }
        guard !projects.isEmpty else { throw ProjectLeadCampaignError.invalidProjects }
        return projects
    }

    private func listedCampaignProjects() -> [PersistedProject] {
        projectController.listedProjects
            .filter { $0.id != projectController.chatContainer?.id }
            .sorted { $0.canonicalPath.localizedStandardCompare($1.canonicalPath) == .orderedAscending }
    }

    private func directUserMessage(_ requestID: UUID) -> OrchestrationChatMessage? {
        orchestration?.state.chat?.first {
            $0.id == requestID && $0.role == .user && $0.sessionOrigin == nil && $0.provenance == nil
        }
    }

    private func campaignInstructionIntent(
        for project: PersistedProject, delivery: ProjectLeadCampaign.Delivery,
    ) -> String {
        if let assignment = orchestration?.state.settings.projectLeadAssignments?.first(where: {
            $0.projectID == project.id && $0.provisioning?.requestID == delivery.deliveryID
        }) {
            return assignment.id.uuidString
        }
        return delivery.deliveryID.uuidString
    }

    private func campaignLeadBinding(for project: PersistedProject) -> ProjectLeadBinding? {
        orchestration?.projectLead(for: project.id)
    }

    private func campaignLeadBinding(for receipt: NativeInstructionReceipt) -> ProjectLeadBinding? {
        receipt.projectLead ?? orchestration?.projectLead(for: receipt.target.projectID)
    }

    private func projectLeadCampaignBrief(
        project: PersistedProject, campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery,
    ) -> String {
        "Auftrag vom Cockpit-Orchestrator für ausschließlich \(project.name). Koordiniere die Arbeit über eigene "
            + "Worker-Sessions mit nativen Goals und prüfe ihre Rückgaben. Bearbeite Projektdateien nicht selbst.\n\n"
            + "Handbacks an eigene Worker: cockpit_note an die bestehende Worker-Session senden und die "
            + "Zustellquittung prüfen. Nenne dabei delegation_id und konkrete Belege im Text; eine Notiz ist "
            + "Information für denselben Auftrag und ersetzt weder Nutzerfreigabe noch Worker-Goal.\n\n"
            + "Dies ist Projektlauf \(campaign.originalRequestID.uuidString), Abschnitt "
            + "\(delivery.deliveryID.uuidString). Du bist kein delegierter Worker: cockpit_report und eine "
            + "delegation_id sind für deine Rückgabe nicht erforderlich. Der gebundene Ergebnisauftrag mit "
            + "Rückgabe-ID \(ProjectLeadCampaign.resultInstructionID(deliveryID: delivery.deliveryID).uuidString) "
            + "wird dir im selben Thread separat zugestellt. Frage den Nutzer nicht nach internen IDs; "
            + "arbeite unabhängig daran weiter.\n\n"
            + "Nutzeranfrage:\n\(campaign.originalRequestText)\n\n"
            + "Projektbezogener Auftrag:\n\(campaign.task)"
    }

    func campaignHasOpenDuties(binding: ProjectLeadBinding, since dispatchedAt: Date?) -> Bool {
        campaignHasOpenDuties(parents: [binding.sessionID], since: dispatchedAt)
    }

    func campaignHasOpenDuties(parents: Set<SessionID>, since dispatchedAt: Date?) -> Bool {
        // Historical workers do not hold this delivery; an absent boundary cannot release it.
        guard let dispatchedAt else { return true }
        return CockpitWorkerLinks.shared.links.values.contains {
            !$0.reported && parents.contains($0.parent) && $0.startedAt >= dispatchedAt
        }
    }

    func projectLeadCampaignResultBrief(
        campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery, binding: ProjectLeadBinding,
    ) -> String {
        let resultID = delivery.resultInstructionID ?? ProjectLeadCampaign
            .resultInstructionID(deliveryID: delivery.deliveryID)
        let cwd = projectLeadSession(binding)?.path ?? ""
        return "Dieser Projektabschnitt darf erst abgeschlossen werden, wenn alle beauftragten Worker ihre "
            + "Rückgaben vorliegen und keine Delegationsfreigabe offen ist. Gib danach genau einmal das Ergebnis über "
            + "cockpit_project_lead_campaign_result: campaign_request_id=\(campaign.originalRequestID.uuidString), "
            + "delivery_id=\(delivery.deliveryID.uuidString), project_id=\(delivery.projectID.rawValue.uuidString), "
            + "campaign_instruction_intent_id=\(delivery.instructionIntentID ?? ""), "
            + "result_instruction_intent_id=\(resultID.uuidString), cwd=\(cwd), status, summary, path, next_step. "
            + "Falls das Werkzeug fehlt: antworte als endgültige, ungekürzte Antwort ausschließlich mit diesem "
            + "Envelope. Kein cockpit_report, keine Nutzerfrage. JSON nach diesem Prefix:\n"
            + ProjectLeadCampaignResultEnvelope.prefix
            + "{\"campaignRequestID\":\"\(campaign.originalRequestID.uuidString)\","
            + "\"deliveryID\":\"\(delivery.deliveryID.uuidString)\","
            + "\"projectID\":\"\(delivery.projectID.rawValue.uuidString)\","
            + "\"campaignInstructionIntentID\":\"\(delivery.instructionIntentID ?? "")\","
            + "\"resultInstructionIntentID\":\"\(resultID.uuidString)\",\"outcome\":\"erfolg\","
            + "\"summary\":\"<Ergebnis>\",\"path\":\"<Pfad>\",\"nextStep\":\"<Nächster Schritt>\"}. "
            + "Bei keinem Erfolg outcome fehler, zeitueberschreitung oder abbruch setzen."
    }
}
