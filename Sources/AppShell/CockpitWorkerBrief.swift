import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// Git's view of a worker's branch, so the result is judged by its diff, not its summary.
enum WorkerEvidence {
    static func text(_ evidence: BranchEvidence?) -> String {
        guard let evidence else { return "" }
        guard !evidence.isEmpty else {
            return "\n\nNachweis aus Git: Branch \(evidence.branch) enthält keine Änderungen."
        }
        var lines = ["", "Nachweis aus Git (Branch \(evidence.branch), Basis \(evidence.base)):"]
        if !evidence.commits.isEmpty {
            lines.append("\(evidence.commits.count) Commits: " + evidence.commits.prefix(8).joined(separator: "; "))
        }
        if !evidence.diffStat.isEmpty {
            lines.append(evidence.diffStat)
        }
        if !evidence.uncommitted.isEmpty {
            lines.append("Nicht committet: " + evidence.uncommitted.prefix(10).joined(separator: ", "))
        }
        lines.append(
            "Prüfe vor dem Übernehmen den tatsächlichen Diff (git diff \(evidence.base)...\(evidence.branch)) "
                + "gegen die Abnahmekriterien, nicht nur die Zusammenfassung.",
        )
        return "\n" + lines.joined(separator: "\n")
    }
}

enum WorkerBrief {
    /// `asChat`: a chat reports results and milestones as its rules say, not once like a worker.
    static func render(
        task: String, delegationID: String?, parentTitle: String?, directory: String, branch: String?,
        busyFiles: [String] = [], contract: DelegationContract? = nil, keepsTaskList: Bool = false,
        asChat: Bool = false, readOnly: Bool = false, context: String? = nil, placement: [String] = [],
    ) -> String {
        let readOnly = readOnly || explicitlyReadOnly(task: task)
        var lines = [
            "Auftrag vom Terminal-Cockpit-Orchestrator" + (parentTitle.map { " für „\($0)“" } ?? "") + ":",
            task,
        ]
        if let contract {
            lines.append(contractSection(contract, task: task, readOnly: readOnly))
        }
        // Context pack (D2): required sources and code map, so the worker does not scan the repository.
        if let context {
            lines.append(context)
        }
        if let branch, !readOnly {
            lines.append(
                "Du arbeitest im eigenen Git-Worktree \(directory) auf Branch \(branch). "
                    + "Committe deine Änderungen dort.",
            )
        }
        lines.append(contentsOf: readOnly ? [readOnlyLine(directory)] : placement)
        if keepsTaskList, !readOnly {
            lines.append(WorkerChecklistText.briefLine)
        }
        if !busyFiles.isEmpty {
            lines.append(
                "Die Ursprungssession bearbeitet gerade, noch nicht committet: "
                    + busyFiles.prefix(15).joined(separator: ", ")
                    + ". Du siehst diese Änderungen nicht; ändere diese Dateien nur, wenn dein Auftrag es verlangt.",
            )
        }
        if let delegationID {
            lines.append(roleLine(parentTitle: parentTitle))
            lines.append(contentsOf: reportingLines(delegationID, asChat: asChat, readOnly: readOnly))
        }
        lines.append(ReplyConvention.instruction)
        return lines.joined(separator: "\n\n")
    }

    static func readOnlyLine(_ directory: String) -> String {
        "Du arbeitest ausschließlich lesend im zugewiesenen Verzeichnis \(directory). "
            + "Lege keine Dateien, Commits, Worktrees oder persistenten Aufgabenlisten an."
    }

    /// Who the lead and the orchestrator are for; only the worker carries the goal (18.10.2026).
    static func roleLine(parentTitle: String?) -> String {
        "Rollen: Dein Lead" + (parentTitle.map { " „\($0)“" } ?? "") + " hat kein natives Goal; er nimmt "
            + "deinen Report ab, entscheidet über die Integration und beantwortet deine Notizen (cockpit_note). "
            + "Das Ziel dieses Auftrags trägst nur du. Der Orchestrator ist nur für projektübergreifende oder im "
            + "Projekt unlösbare Fälle zuständig."
    }

    private static func reportingLines(_ delegationID: String, asChat: Bool, readOnly: Bool) -> [String] {
        let toolCall = "Ermittle die Cockpit-Werkzeuge im aktuellen Turn neu und rufe die angebotene Form direkt auf. "
            + "Falls ALL_TOOLS bereitsteht, nach Namen mit Endung __cockpit_report oder __cockpit_note filtern "
            + "und tools[gefundenerName] aufrufen; frühere mcp__-Namen mit Server-Hash nie wiederverwenden. "
            + "Prüfe eine echte Tool-Quittung. Ein fehlender functions.exec-Eintrag belegt nur eine fehlende "
            + "Tool-Brücke dieses Turns, keinen Ausfall des Cockpit-MCP-Servers. Shell-Echos sind keine Aufrufe; "
            + "starte keinen eigenen MCP-Server als Ersatz."
        guard !(asChat && !readOnly) else {
            return [
                "Melde Ergebnisse und wichtige Zwischenstände mit dem Werkzeug cockpit_report und delegation_id "
                    + "\"\(delegationID)\": status (erfolg, fehler, zeitueberschreitung oder abbruch), path "
                    + "(dieser Ordner oder die Datei), next_step und eine knappe Zusammenfassung. "
                    + DelegationContract.reportClosingInstruction,
                DelegationContract.ticketCompletionInstruction,
                toolCall,
            ]
        }
        return [
            "Wenn du fertig bist oder die Stop-Bedingung greift, rufe genau einmal das Werkzeug cockpit_report "
                + "mit delegation_id \"\(delegationID)\" auf: status (erfolg, fehler, zeitueberschreitung "
                + "oder abbruch), path (Worktree, Branch oder Datei), next_step und eine knappe Zusammenfassung "
                + reportSummaryFields(readOnly: readOnly),
            DelegationContract.ticketCompletionInstruction,
            toolCall,
            completionWorkflow(readOnly: readOnly),
        ]
    }

    private static func completionWorkflow(readOnly: Bool) -> String {
        if readOnly {
            return """
            Wenn die lesenden Abnahmekriterien erfüllt sind, melde mit Status erfolg und schließe das eigene
            native Goal als erreicht ab. Eine nicht erreichbare optionale Cockpit-, Jev-, Reserve- oder
            Statusquittung ist als Evidenzlücke im Bericht zu nennen, blockiert aber weder den Erfolg noch
            den Abschluss der bereits vollständig ausgeführten Recherche. Sende keinen zusätzlichen Warte-
            oder Blockerbericht, wenn der Abschlussbericht angenommen wurde.
            """
        }
        return """
        Nach erfüllten Abnahmekriterien das eigene native Goal als erreicht abschließen und Ergebnis an den
        zuständigen Lead übergeben. Der Lead/Orchestrator schließt die erledigte Session. Neue unabhängige
        Aufgaben bekommen eine neue Session und ein eigenes Goal mit frischem Kontext; offene Follow-ups
        bleiben beim vorhandenen Auftrag. Blockierte Ziele niemals als erfüllt markieren.
        Bevor du wegen einer Abhängigkeit wartest, melde den konkreten Blocker einmal über
        cockpit_orchestrator_message: eigene Session-/Thread-ID, vorhandener Auftrag, fehlende Bedingung,
        zuständiger Owner, Beleg und nächste ausführbare Handlung. Nutze cockpit_note für die direkte
        Abstimmung mit dem vorhandenen Lead. Wartest du auf Freigabe deines Leads, rufe cockpit_wait_for (kind
        note, Ziel dein Lead) und beende den Turn; das Cockpit parkt dein Ziel bis zur Notiz. Vorhandene Freigaben
        prüfen und weitergeben; eine fehlende Übergabe ist nicht automatisch eine neue Nutzerentscheidung. Arbeite
        an unabhängig freigegebenen Teilen weiter. Ein konkreter Handback setzt denselben Auftrag fort. Unveränderte
        Meldungen nicht wiederholen, keine Ersatzsession für dieselbe Blockade und kein zweites Abschlussreport senden.
        """
    }

    static func explicitlyReadOnly(task: String) -> Bool {
        // A feature named "read-only mode" is still a writing task. Only a standalone scope
        // instruction in the actual brief may infer read-only execution; the explicit flag wins.
        task.split(whereSeparator: { $0.isNewline || $0 == "." || $0 == ";" }).contains { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            return line == "nur lesen" || line.hasPrefix("nur lesen,") || line.hasPrefix("nur lesend")
                || line == "read-only" || line.hasPrefix("read-only:")
        }
    }

    private static func reportSummaryFields(readOnly: Bool) -> String {
        (readOnly
            ? "(Ergebnis, Quellen, offene Evidenz, wie geprüft). "
            : "(Ergebnis, Commits, offene Punkte, wie geprüft). " + DelegationContract.followUpInstruction + " ")
            + DelegationContract.reportClosingInstruction
    }

    /// Acceptance criteria, owned files, non-goals, check budget and stop condition as the worker sees them.
    static func contractSection(_ contract: DelegationContract, task: String, readOnly: Bool = false) -> String {
        var lines = ["Abnahmekriterien:"] + contract.acceptanceCriteria.map { "- \($0)" }
        if readOnly {
            lines.append("Lesebereich (nur lesen, nichts ändern): " + contract.ownedFiles.joined(separator: ", "))
            lines
                .append(
                    "Die genannten Pfade begrenzen ausschließlich die Recherche und verleihen keine Schreibownership.",
                )
        } else {
            lines.append("Eigene Dateien (nur diese änderst du): " + contract.ownedFiles.joined(separator: ", "))
            lines.append(executionModeLine(for: contract))
        }
        if !contract.nonGoals.isEmpty {
            lines.append("Nicht-Ziele: " + contract.nonGoals.joined(separator: "; "))
        }
        lines += interfaceLines(contract)
        lines.append(budgetLine(contract, task: task))
        lines.append("Stop-Bedingung: " + contract.stopCondition)
        return lines.joined(separator: "\n")
    }

    /// The worker's task class and, below demanding, the escalation rule (ADR 0040).
    static func taskClassSection(_ taskClass: DelegationTaskClass, source: String, note: String?) -> String {
        var lines = ["Aufgabenklasse: \(taskClass.rawValue) (\(source))."] + (note.map { [$0] } ?? [])
        if taskClass != .demanding {
            lines.append(
                "Scheitert dein erster Fix, kehre einmal zur Planung zurück: Ursache klären, Vorgehen neu "
                    + "planen, erst dann weiter ändern. Ist die Abnahme nach dieser einen Korrekturrunde weiter "
                    + "nicht erfüllt, melde mit cockpit_report Status fehler und next_step „eskalieren“; der Lead "
                    + "delegiert dann einmal auf der nächsthöheren Klasse.",
            )
        }
        return lines.joined(separator: "\n")
    }

    /// An explicit check budget defines the work's scope; keyword heuristics cannot broaden it.
    static func budgetLine(_ contract: DelegationContract, task: String) -> String {
        let depth = CheckDepth.assess([task] + contract.acceptanceCriteria + contract.ownedFiles)
        guard let own = contract.checkBudget else { return depth.budgetLine }
        return "Prüfbudget: \(own)"
    }
}

/// The one message a delegation's result produces in the requesting session.
enum WorkerResultMessage {
    static func render(
        delegationID: String, provider: String, outcome: DelegationOutcome, summary: String, path: String?,
        nextStep: String?, cost: String? = nil, inChat: Bool = false,
    ) -> String {
        let round = correctionRound(delegationID: delegationID, summary: summary)
            .map { " · Korrekturrunde \($0): kein weiterer Bericht folgt, die Abnahme liegt bei dir" } ?? ""
        var lines = ["[Cockpit] Ergebnis der Delegation \(delegationID) (\(provider)): \(outcome.title)" + round]
        lines.append("Pfad: " + (path ?? "unbekannt"))
        // A chat has no diff or worktree; its results are files in its folder.
        lines.append("Nächster Schritt: " + (nextStep.map { _ in "laut Rückgabe unten" }
                ?? (inChat ? chatNextStep : defaultNextStep(outcome))))
        if let cost {
            lines.append(cost)
        }
        // The worker's own words are foreign text (ADR 0027); the Cockpit's lines above stay unmarked.
        let reported = (nextStep.map { DelegationChatPresentation.workerNextStep + $0 + "\n" } ?? "") + summary
        lines.append("Rückgabe des Workers. " + CockpitRelayFence.shortRule)
        lines.append(CockpitRelayFence.wrap(reported, source: .report, seed: delegationID))
        return lines.joined(separator: "\n")
    }

    static let chatNextStep = "Ergebnis im Chat-Ordner prüfen."

    /// TC#253: a taken correction report's round by delegation and exact summary; a first report stays plain.
    private nonisolated(unsafe) static var rounds: [String: (round: Int, summary: String)] = [:]
    private static let roundsLock = NSLock()

    static func noteCorrectionRound(_ round: Int, delegationID: String, summary: String) -> Int {
        roundsLock.withLock { rounds[delegationID] = (round, summary) }
        return round
    }

    static func correctionRound(delegationID: String, summary: String) -> Int? {
        roundsLock.withLock { rounds[delegationID].flatMap { $0.summary == summary ? $0.round : nil } }
    }

    static func defaultNextStep(_ outcome: DelegationOutcome) -> String {
        switch outcome {
        case .success: "Diff gegen die Abnahmekriterien prüfen und übernehmen."
        case .failure: "Fehler lesen und den Teil selbst erledigen oder enger neu delegieren."
        case .timeout: "Stand im Worktree prüfen; übernehmen, was fertig ist, oder den Rest selbst erledigen."
        case .cancelled: "Worktree prüfen und den Teil selbst erledigen oder neu delegieren."
        }
    }
}

/// Who may write where: one writing worker per project by default; more only in their own
/// worktrees with owned files that overlap no running worker's.
enum WorkerAdmission {
    struct Running: Equatable {
        let delegationID: String
        let ownedFiles: [String]
        /// The session that delegated this claim; nil when no link proves one.
        var parent: SessionID?
        /// A fail-closed placeholder for missing evidence; it belongs to no delegation.
        var reserved = false
    }

    /// Claim of move evidence that could not be read: fail-closed, owned by no delegation.
    static let unconfirmedProjectMove = Running(
        delegationID: "project-move-unconfirmed", ownedFiles: [], reserved: true,
    )
    /// Placeholder claim IDs a delegation must not take as its handoff_id.
    static let reservedClaimIDs: Set = [unconfirmedProjectMove.delegationID]

    static func requireUnreservedHandoffID(_ id: String) throws {
        let bare = id.hasPrefix("worker-handoff:") ? String(id.dropFirst("worker-handoff:".count)) : id
        guard !reservedClaimIDs.contains(bare) else { throw OrchestratorActionError.reservedHandoffID(id) }
    }

    enum Verdict: Equatable { case allowed, needsWorktree, overlaps(delegationID: String, files: [String]) }

    /// A linked worker starts only with acceptance criteria, owned files, non-goals and a stop.
    static func completeContract(_ contract: DelegationContract?) throws -> DelegationContract {
        guard let contract, contract.missingFields.isEmpty else {
            throw OrchestratorActionError.contractIncomplete(
                contract?.missingFields ?? ["Abnahmekriterien", "eigene Dateien", "Stop-Bedingung"],
            )
        }
        return contract
    }

    static func check(ownedFiles: [String], inWorktree: Bool, running: [Running]) -> Verdict {
        guard !running.isEmpty else { return .allowed }
        guard inWorktree else { return .needsWorktree }
        for worker in running {
            let shared = DelegationContract.overlapping(ownedFiles, worker.ownedFiles)
            if !shared.isEmpty || ownedFiles.isEmpty || worker.ownedFiles.isEmpty {
                return .overlaps(delegationID: worker.delegationID, files: shared)
            }
        }
        return .allowed
    }
}
