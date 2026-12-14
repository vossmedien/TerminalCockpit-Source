import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionFeature

/// Jev's task class for a project-lead delegation (ADR 0040), asked through the same client,
/// deadline and daily budget as external delegations. Only a live, confident, known class applies;
/// otherwise the lead's `task_class` (passed to Jev as a hint) or today's default decides.
struct LeadJevClass: Equatable {
    var applied: DelegationTaskClass?
    var recommendation: ExternalDelegationReceipt.JevRecommendation
}

extension CockpitRootView {
    func leadJevClass(_ request: DelegationRequest, project: PersistedProject) async -> LeadJevClass {
        let jev = CockpitJev.shared
        let mode = jev.mode(.sessionState, project: project.name)
        guard mode != .off else {
            return .init(applied: nil, recommendation: .init(state: .unavailable, reason: String(
                localized: "Jev ist für dieses Projekt aus.", bundle: .main,
            )))
        }
        let consult = DecisionRequest(
            sites: [.sessionState], project: project.name, sessionID: nil,
            state: DecisionState(
                goal: request.goal ?? request.task, screenTail: request.task,
                lastMessage: request.taskClass.map { "Einschätzung des Leads, task_class: " + $0.rawValue } ?? "",
                contract: request.contract.map { WorkerBrief.contractSection($0, task: request.task) },
            ),
            baselines: [.sessionState: DecisionCatalog.SessionState.orchestratorCanAnswer.rawValue],
        )
        let record = await Self.firstResult(within: Self.externalJevDeadline) {
            await jev.consult(consult)[.sessionState]
        }
        return Self.leadJevClass(
            record: record, mode: mode,
            threshold: min(jev.settings.threshold(for: .sessionState), Self.delegationClassThreshold),
        )
    }

    /// No record (error, budget, deadline), a weak or unknown class, or a non-live site leaves the
    /// class to the lead's hint; the receipt keeps Jev's view either way. Only the class's confidence
    /// counts here; the context-dependency answer is recorded, never a gate.
    static func leadJevClass(record: DecisionRecord?, mode: DecisionMode, threshold: Double) -> LeadJevClass {
        guard let record else {
            return .init(applied: nil, recommendation: .init(
                state: .unavailable, reason: "Keine Jev-Antwort: Fehler, Budget oder länger als 3 s.",
            ))
        }
        guard let hint = DecisionDelegationRecommendation(classOf: record, minimumConfidence: threshold) else {
            return .init(applied: nil, recommendation: .init(
                state: .unavailable, decisionID: record.id.uuidString,
                reason: "Jev-Klasse fehlt oder liegt unter der Schwelle.",
            ))
        }
        let applied = mode == .live ? hint.modelRequirement.taskClass : nil
        let reason = applied != nil ? "Jev-Klasse gilt." : mode == .live ? "Jev-Klasse unklar." : "Jev beobachtet nur."
        return .init(applied: applied, recommendation: .init(
            state: .observing, decisionID: hint.decisionID.uuidString,
            modelRequirement: hint.modelRequirement.rawValue, contextDependency: hint.contextDependency.rawValue,
            reason: reason,
        ))
    }

    /// A lead's model counts only with `model_reason` (user decision 26.10.2026): an effort alone or a
    /// model without a reason is no model choice. Both are dropped so Jev's class and the register route
    /// the worker; the note says what was ignored and lands in the receipt.
    static func leadModelChoice(_ request: DelegationRequest) -> (request: DelegationRequest, note: String?) {
        let reason = request.modelReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let model = request.model, !reason.isEmpty {
            return (request, "Modell \(model) des Leads gilt: \(reason).")
        }
        guard request.model != nil || request.reasoning != nil else { return (request, nil) }
        let named = [request.model, request.reasoning].compactMap(\.self).joined(separator: "/")
        var routed = request
        routed.model = nil
        routed.reasoning = nil
        let note = request.model == nil
            ? "Denkstufe \(named) des Leads ist keine Modellwahl; die Aufgabenklasse entscheidet."
            : "Vorgabe \(named) des Leads ohne model_reason ignoriert; die Aufgabenklasse entscheidet."
        return (routed, note)
    }

    /// Jev's view for the receipt only: a justified model or an escalated class decides instead.
    static func consulted(_ advice: LeadJevClass, explicit: Bool) -> LeadJevClass {
        var recommendation = advice.recommendation
        if explicit {
            recommendation.reason = "Jev befragt; das begründete Modell des Leads gilt."
        }
        return .init(applied: nil, recommendation: recommendation)
    }

    /// The worker's model: a justified model of the lead, else Jev's class, else the lead's class,
    /// else `fallback`; the catalog of the worker's account confirms it in every case.
    func leadWorkerSelection(
        _ request: DelegationRequest, project: PersistedProject, provider: WorkerProvider, account: AccountID,
        fallback: SessionModelSelection, jev: LeadJevClass?, free: WorkerTaskClassRouting.Outcome? = nil,
        note: String? = nil,
    ) async throws -> (selection: SessionModelSelection, routing: WorkerTaskClassRouting.Outcome) {
        let explicit = request.model != nil
        // OpenCode has no account catalog: its free catalog was checked by the route, and the launch
        // checks the model again (`OpenCodeSessionSupport.requireWorker`).
        if provider == .opencode {
            var routing = free ?? WorkerTaskClassRouting.Outcome(
                taskClass: WorkerTaskClassRouting.effectiveClass(
                    explicit: explicit, jev: jev?.applied, lead: request.taskClass,
                ).0, source: explicit ? .requester : .lead,
            )
            routing.note = Self.joinedNote(routing.note, note)
            let selection = try openCodeWorkerSelection(
                model: routing.selection?.model ?? request.model, taskClass: routing.taskClass,
                planFirst: request.planFirst, project: project, account: account,
            )
            await noteLeadRouting(request.id, provider: provider, selection: selection, routing: routing, jev: jev)
            return (selection, routing)
        }
        await modelCatalogController.load(accountID: account)
        let catalog = modelCatalogController.state(for: account)
        var routing = WorkerTaskClassRouting.resolve(
            explicit: explicit, jev: jev?.applied, lead: request.taskClass, provider: provider,
            fallbackModel: fallback.model, catalog: catalog,
        )
        routing.note = Self.joinedNote(note, routing.note)
        let model = request.model ?? routing.selection?.model ?? fallback.model
        let selection = try WorkerModelCompatibility.delegationSelection(
            model: model,
            reasoning: request.reasoning ?? routing.selection?.reasoningEffort
                ?? (model == fallback.model ? fallback.reasoningEffort : nil),
            catalog: catalog,
        )
        try WorkerModelCompatibility.require(provider: provider, model: selection.model)
        await noteLeadRouting(request.id, provider: provider, selection: selection, routing: routing, jev: jev)
        return (selection, routing)
    }

    static func joinedNote(_ first: String?, _ second: String?) -> String? {
        let parts = [first, second].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Jev's class, the effective provider and the applied model go to the session receipt and the log.
    func noteLeadRouting(
        _ id: String, provider: WorkerProvider? = nil, selection: SessionModelSelection,
        routing: WorkerTaskClassRouting.Outcome, jev: LeadJevClass?,
    ) async {
        var recommendation = jev?.recommendation ?? .init(state: .unavailable, reason: "Modell vom Lead gesetzt.")
        recommendation.taskClass = routing.taskClass?.rawValue
        recommendation.taskClassSource = routing.source.rawValue
        if let note = routing.note {
            recommendation.reason = [recommendation.reason, note].compactMap(\.self).joined(separator: " ")
        }
        let line = "delegation \(id) class \(routing.taskClass?.rawValue ?? "-") source \(routing.source.rawValue) "
            + "jev \(jev?.recommendation.modelRequirement ?? "-") model \(selection.model) "
            + "effort \(selection.reasoningEffort) "
            + "window \(CockpitCompactionWindows.workerTokens(for: routing.taskClass)) note \(routing.note ?? "-")"
        CockpitOrchestrationLog.logger.info("\(line, privacy: .public)")
        let inbox = DelegationInbox.standard
        let (model, effort, jevNote, routedProvider) = (
            selection.model, selection.reasoningEffort, recommendation, provider?.rawValue,
        )
        // Awaited, so a later settle of the same receipt cannot be overwritten by this earlier note.
        await Task.detached(priority: .utility) {
            _ = inbox.noteSessionRouting(
                id: id, model: model, reasoning: effort, jev: jevNote, provider: routedProvider,
            )
        }.value
    }
}
