import ClaudeCLIAdapter
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ReleaseChannelFeature
import SessionFeature

/// The existing native journal owns the reserved original and its first request, without any Goal:
/// leads never carry a native goal (user rule 18.10.2026, `CockpitGoalFreeRoles`).
@MainActor
enum CockpitProjectLeadLaunchPayload {
    /// Every new launch is goal-free; only `reconstructed` rebuilds an earlier original for verification.
    static func record(
        assignment: ProjectLeadAssignment, reservation: ProjectLeadAssignment.Provisioning,
        project: PersistedProject, accountID: AccountID, selection: SessionModelSelection,
        permissions: SessionPermissionConfiguration, text: String, provider: WorkerProvider = .codex,
        sender: SessionInputSender = .user, now: Date = Date(),
    ) throws -> NativeInstructionRecord {
        try reconstructed(
            assignment: assignment, reservation: reservation, project: project, accountID: accountID,
            selection: selection, permissions: permissions, text: text, provider: provider, sender: sender,
            now: now, policy: .eventDriven,
        )
    }

    /// An original exactly as its policy wrote it, so earlier goal-carrying launches stay verifiable.
    static func reconstructed(
        assignment: ProjectLeadAssignment, reservation: ProjectLeadAssignment.Provisioning,
        project: PersistedProject, accountID: AccountID, selection: SessionModelSelection,
        permissions: SessionPermissionConfiguration, text: String, provider: WorkerProvider = .codex,
        sender: SessionInputSender = .user, now: Date = Date(), policy: Policy,
    ) throws -> NativeInstructionRecord {
        guard assignment.projectID == project.id, reservation.sessionID == assignment.provisioningSessionID,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProjectLeadBindingError.invalid
        }
        let intent = assignment.id.uuidString
        let request = try firstRequest(
            project: project, reservation: reservation, text: text, intent: intent, provider: provider, policy: policy,
        )
        guard request.body.utf8.count <= NativeInstructionRecord.maximumTextBytes else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        let action = OrchestratorAction(
            kind: .startSession, project: project.id.rawValue.uuidString, provider: provider.rawValue,
            task: text, goal: request.objective, role: "Projekt-Lead", model: selection.model,
            reasoning: selection.reasoningEffort, handoffID: intent,
        )
        let digest = try CockpitRootView.workerContractDigest(action)
        let plan = NativeInstructionLaunchPlan(
            handoffID: intent, contractDigest: digest, workingDirectory: project.canonicalPath,
            providerIdentifier: provider.rawValue, model: selection.model, reasoningEffort: selection.reasoningEffort,
            permissions: permissions,
            requestedGoalDigest: request.goalDigest,
        )
        var receipt = NativeInstructionReceipt(
            receiptID: assignment.id, intentID: intent,
            payloadDigest: CockpitRootView.nativeInstructionPayloadDigest(payloadIdentity: digest, text: request.body),
            target: .init(
                sessionID: reservation.sessionID, projectID: project.id, accountID: accountID,
                threadID: nil, engineIdentifier: provider == .claude ? "claude" : "codex", runtimeRevision: nil,
            ), queuedAt: now, updatedAt: now, phase: .waiting, launchPlan: plan,
        )
        receipt.authorizationID = intent
        receipt.authorizationScope = ProjectLeadAssignment.instructionScope
        return .init(receipt: receipt, text: request.body, senderIdentifier: sender.rawValue)
    }

    /// A status retry cannot change the original message, account, reserved target or launch contract.
    static func requireOriginalRequest(
        _ stored: NativeInstructionRecord, assignment: ProjectLeadAssignment,
        reservation: ProjectLeadAssignment.Provisioning, project: PersistedProject, text: String,
        sender: SessionInputSender = .user,
    ) throws {
        guard let plan = stored.receipt.launchPlan else { throw ProjectLeadBindingError.invalid }
        let proposed = try reconstructed(
            assignment: assignment, reservation: reservation, project: project,
            accountID: stored.receipt.target.accountID,
            selection: .init(model: plan.model, reasoningEffort: plan.reasoningEffort),
            permissions: plan.permissions, text: text, provider: WorkerProvider.requested(plan.providerIdentifier),
            sender: sender, now: stored.receipt.queuedAt,
            policy: plan.requestedGoalDigest == nil ? .eventDriven : .current,
        )
        let earlierMatches = try plan.requestedGoalDigest == nil
            ? earlierGoalFreeBodyMatches(stored, reservation: reservation, text: text)
            : earlierBodyMatches(stored, project: project, reservation: reservation, text: text)
        let originalBodyMatches = stored.text == proposed.text
            && stored.receipt.payloadDigest == proposed.receipt.payloadDigest
        guard originalBodyMatches || earlierMatches,
              stored.receipt.receiptID == proposed.receipt.receiptID,
              stored.receipt.intentID == proposed.receipt.intentID,
              stored.receipt.target == proposed.receipt.target,
              stored.receipt.launchPlan == proposed.receipt.launchPlan,
              stored.receipt.authorizationID == proposed.receipt.authorizationID,
              stored.receipt.authorizationScope == proposed.receipt.authorizationScope,
              stored.receipt.goalRequest == proposed.receipt.goalRequest,
              stored.senderIdentifier == proposed.senderIdentifier else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
    }

    private static func firstRequest(
        project: PersistedProject, reservation: ProjectLeadAssignment.Provisioning, text: String,
        intent: String, provider: WorkerProvider, policy: Policy,
    ) throws -> (body: String, objective: String?, goalDigest: String?) {
        if policy == .eventDriven {
            return (instructionBody(goalText: firstRequestMark(reservation) + text, policy: policy), nil, nil)
        }
        let objective = "Projekt-Lead · \(project.name)\nErste Anfrage: \(reservation.requestID)\n\n" + text
        let goal = try CockpitNativeGoalInstruction.payload(objective, intentID: intent)
        return (
            instructionBody(goalText: goalText(provider, objective: objective, goal: goal.text), policy: policy),
            objective,
            goal.objectiveDigest,
        )
    }

    /// Originals sent before the reply convention or the delegation policy keep their exact body.
    private static func earlierBodyMatches(
        _ stored: NativeInstructionRecord, project: PersistedProject,
        reservation: ProjectLeadAssignment.Provisioning, text: String,
    ) throws -> Bool {
        guard let plan = stored.receipt.launchPlan else { return false }
        let objective = "Projekt-Lead · \(project.name)\nErste Anfrage: \(reservation.requestID)\n\n" + text
        let goal = try CockpitNativeGoalInstruction.payload(objective, intentID: stored.receipt.intentID)
        let provider = try WorkerProvider.requested(plan.providerIdentifier)
        let earlier = [
            instructionBody(
                goalText: goalText(provider, objective: objective, goal: goal.text),
                policy: .delegating,
            ), instructionBody(goalText: goal.text, policy: .legacy),
        ]
        return matchesAny(stored, earlier, contractDigest: plan.contractDigest)
    }

    static let claudeGoalMarker = "Ziel dieser neuen Sitzung:\n"

    static func isGoalFreeBootstrap(_ record: NativeInstructionRecord) -> Bool {
        guard let plan = record.receipt.launchPlan else { return false }
        return plan.requestedGoalDigest == nil && record.receipt.goalRequest == nil
            && record.text.hasPrefix(goalFreeHeader)
    }

    /// A Claude lead's objective, read back from its accepted original and proven by the plan's digest.
    static func claudeGoal(_ record: NativeInstructionRecord) -> String? {
        guard let plan = record.receipt.launchPlan, plan.providerIdentifier == WorkerProvider.claude.rawValue,
              let marker = record.text.range(of: claudeGoalMarker) else { return nil }
        let objective = String(record.text[marker.upperBound...])
        guard let goal = try? CockpitNativeGoalInstruction.payload(objective, intentID: record.receipt.intentID),
              goal.objectiveDigest == plan.requestedGoalDigest else { return nil }
        return objective.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Claude takes the objective for its own `/goal` driver, Codex the create-only goal request.
    private static func goalText(_ provider: WorkerProvider, objective: String, goal: String) -> String {
        provider == .claude ? claudeGoalMarker + objective : goal
    }

    /// The first request's wording over time: `legacy` before delegation to workers, `delegating`
    /// before the reply convention (ADR 0037), `current` with it.
    enum Policy {
        case legacy, delegating, current, eventDriven
    }

    private static func instructionBody(goalText: String, policy: Policy) -> String {
        if policy == .eventDriven {
            return goalFreeHeader + goalFreeRule + " " + roleInstruction + " " + subagentRule + " "
                + ReplyConvention.instruction + "\n\n" + goalText
        }
        let instruction = if policy == .legacy {
            "Nutze die vorhandenen Cockpitwerkzeuge; unabhängige Teilaufträge bekommen eigene Sessions und Goals. "
        } else {
            "Delegiere konkrete Recherche und Implementierung an frische Worker-Sessions mit eigenen nativen Goals; "
                + "bearbeite Projektdateien nicht selbst. Prüfe und integriere ihre Ergebnisse als Projekt-Lead, "
                + "und halte offene Teilaufträge bis zur belegten Rückgabe nach. "
                + "Nutze dafür die vorhandenen Cockpitwerkzeuge. "
        }
        return "Du koordinierst dieses Projekt direkt in seinem ursprünglichen nativen Thread. "
            + instruction + "Ergebnisse gehen direkt an ihren bestehenden Owner. Erhalte Nutzerstopps, Accounts, "
            + "fremde Änderungen und offene Lieferpflichten."
            + (policy == .current ? " " + legacySubagentRule + " " + ReplyConvention.instruction : "")
            + "\n\n" + goalText
    }

    private static let goalFreeHeader = "Projekt-Lead-Rollenauftrag (ereignisgesteuert):\n"

    nonisolated static let roleInstruction = [
        "Deine Projekt-Lead-Rolle ist kein Goal. Lege dafür kein Dauer-Goal an und starte keine fortlaufenden",
        "Iterationen. Koordiniere konkrete Nutzeraufträge und relevante Sessionereignisse; ansonsten bleibst du",
        "bereit und wartest auf den nächsten Anlass. Ein vorhandenes echtes Auftragsgoal gehört zum konkreten",
        "Auftrag: Weise seinen Status getrennt von deiner Rolle aus und erhalte Identität und Verbrauch.",
        "Beende oder ersetze es nicht allein wegen deiner Lead-Rolle. Erhalte Nutzerstopps, Accounts, fremde",
        "Änderungen und offene Lieferpflichten; Ergebnisse gehen an ihren bestehenden Owner.",
        "Die Zuständigkeit verläuft vom Orchestrator über den Projekt-Lead zu seinen Worker-Sessions.",
        "Worker geben Ergebnisse und Blocker an ihren eigenen Projekt-Lead zurück. Konsumiere diese",
        "Rückgaben ereignisgetrieben zeitnah, prüfe und auditiere sie und veranlasse eine konkrete Folgeaktion:",
        "Korrektur-, Integrations- oder Lieferworker oder den Handback an den bestehenden Owner.",
        "Übernimm offene Zuständigkeiten zuerst abgestimmt mit diesem Owner; starte keine doppelte Arbeit.",
        "Ersetze diese Reaktion nicht durch wiederholte Warteschleifen. Der Orchestrator ist nur für",
        "projektübergreifende oder im Projekt unlösbare Zuständigkeitsfälle die letzte Instanz.",
    ].joined(separator: " ")

    nonisolated static let subagentRule = [
        "Als Projekt-Lead darfst du selbst kurz Zuständigkeit und mögliche Duplikate prüfen. " + checkRule,
        "Delegiere konkrete Recherche und Implementierung sowie Reproduktion an frische Worker-Sessions",
        "mit eigenen nativen Goals über cockpit_delegate. Du bearbeitest Projektdateien nicht selbst;",
        "halte offene Teilaufträge bis zur belegten Rückgabe nach. Eigene Subagenten dieser Lead-Session",
        "übernehmen diese Aufgaben nicht. Du änderst keine Dateien, committest, deployst und führst keine",
        "Code- oder UI-Reparaturen selbst durch und startest keine Shell-Befehle mit Seiteneffekt.",
        "cockpit_orchestrator_message ist nur ein Informationsweg und keine Delegation. Eine Ankündigung allein",
        "ist kein gestarteter Worker: Prüfe die tatsächliche eigene Session, den Thread und das konkrete Goal.",
        "Nutze auch die vorhandene lokale Worker-Startfähigkeit im eigenen Projekt unabhängig vom",
        "Zentralorchestrator. Halte Startquittungen und Ownership nach; ein unklarer Start erlaubt keinen",
        "Duplikatstart. Fehlt ein sicherer vorhandener Startweg, melde „\(ReplyMarker.blocker.line) …“.",
        "Nenne bei jeder Delegation task_class (mechanical, routine oder demanding); Arbeit, die größer ist",
        "als eine zusammenhängende Änderung, teilst du in mehrere Delegationen mit disjunkten owned_files und plan_id.",
        "Meldet ein Worker „eskalieren“, delegierst du denselben Auftrag einmal auf der nächsthöheren Klasse.",
        "Setzt ein Auftrag frühere Arbeit fort, nenne deren delegation_id als continues (Cockpit eskaliert).",
    ].joined(separator: " ")

    /// A lead coordinates: the vsmBooking lead gave two tasks to its own subagents when the orchestration
    /// failed, one in another repository, and issued a TLS certificate itself (13.10.2026, ADR 0037).
    nonisolated static let legacySubagentRule = [
        "Als Projekt-Lead bearbeitest du keine Aufgaben selbst: Du änderst keine Dateien, committest, deployst",
        "und führst keine Befehle mit Seiteneffekt aus, weder selbst (auch nicht per Bash oder in fremden",
        "Repositories) noch über eigene Subagenten dieser Lead-Session. Erlaubt sind Lesen, lesende Git-Befehle,",
        "die Cockpit-Werkzeuge (cockpit_delegate, cockpit_note, cockpit_sessions, cockpit_report usw.) und",
        "Rückfragen an den Nutzer; eigene Subagenten dürfen nur lesen und recherchieren. Umsetzung läuft immer",
        "über cockpit_delegate, auch wenn die Orchestrierung ausfällt: Dann wartest du und meldest",
        "„\(ReplyMarker.blocker.line) …“.",
    ].joined(separator: " ")
}

extension CockpitProjectLeadLaunchPayload {
    /// Leads were denied `git fetch` and `git branch -a` when checking a worker's branch (24.10.2026, ADR 0044).
    nonisolated static let checkRule = [
        "Lesende Prüfarbeit (Dateien, Logs, git status/log/diff/branch -a, git fetch [-q] [origin] ohne",
        "weitere Argumente, mit cd statt git -C) erledigst du selbst; Push, Deploy, ssh, Netzabrufe,",
        "Secrets und fremde Projekte nicht.",
    ].joined(separator: " ")

    /// Leads never carry a native goal (user rule 18.10.2026); stated before the role so it is read first.
    nonisolated static let goalFreeRule = [
        "Du hast als Projekt-Lead nie ein natives Goal, weder für deine Rolle noch für die erste oder eine",
        "spätere Anfrage; lege keines an. Du koordinierst, delegierst Umsetzung an Worker, nimmst ihre",
        "Rückgaben ab und bleibst ansonsten bereit. Konkrete Ziele tragen nur die Worker.",
    ].joined(separator: " ")

    /// The request ID is the Cockpit's own launch mark (`CockpitStaleLeadLaunchTasks` reads it back). As a
    /// bare "Erste Anfrage: <UUID>" line it read like a receipt to look up, and a lead spent its first turn
    /// searching for one (TC#64): the line says what it is and that the request follows.
    static func firstRequestMark(_ reservation: ProjectLeadAssignment.Provisioning) -> String {
        "Erste Anfrage: \(reservation.requestID) (Startkennung des Cockpits, keine Quittung und nichts zum "
            + "Nachschlagen). Der Auftrag folgt:\n\n"
    }

    /// Goal-free originals written before the explicit no-goal rule, or with the bare request line, keep
    /// their exact body.
    static func earlierGoalFreeBodyMatches(
        _ stored: NativeInstructionRecord, reservation: ProjectLeadAssignment.Provisioning, text: String,
    ) -> Bool {
        guard let plan = stored.receipt.launchPlan else { return false }
        let rules = roleInstruction + " " + subagentRule + " " + ReplyConvention.instruction
        let request = "\n\nErste Anfrage: \(reservation.requestID)\n\n" + text
        let bodies = [goalFreeHeader + rules + request, goalFreeHeader + goalFreeRule + " " + rules + request]
        return matchesAny(stored, bodies, contractDigest: plan.contractDigest)
    }

    static func matchesAny(_ stored: NativeInstructionRecord, _ bodies: [String], contractDigest: String) -> Bool {
        bodies.contains { text in
            stored.text == text && stored.receipt.payloadDigest == CockpitRootView.nativeInstructionPayloadDigest(
                payloadIdentity: contractDigest, text: text,
            )
        }
    }
}
