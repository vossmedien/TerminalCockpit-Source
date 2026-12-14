import CoreDomain
import Foundation

extension OrchestrationController {
    /// Native subagents currently running under supervised sessions, from the latest snapshots.
    public var activeSubagentCount: Int {
        state.tasks.filter { !$0.isArchived }.reduce(0) { total, task in
            total + (task.snapshot.subagents?.items.count { $0.status == "active" } ?? 0)
        }
    }

    /// Delegations delivered recently whose subagent may not appear in a snapshot yet.
    var pendingDelegationCount: Int {
        let recent = Date().addingTimeInterval(-600)
        return state.journal.count {
            $0.actionKind == .delegation && $0.updatedAt > recent
                && [.preparingDelivery, .sending, .accepted].contains($0.deliveryState)
        }
    }

    func reservesIndependentWorkCapacity(_ intent: OrchestrationIndependentWorkIntent) -> Bool {
        [.unknown, .goalConfirmed].contains(intent.state) && returnedIndependentWorkPackage(intent) == nil
    }

    var activeIndependentWorkCount: Int {
        state.journal.compactMap(\.independentWork).count { reservesIndependentWorkCapacity($0) }
    }

    var freeSubagentCapacity: Int? {
        state.settings.subagentCapacity.map {
            max(0, $0 - activeSubagentCount - pendingDelegationCount - activeIndependentWorkCount)
        }
    }

    /// A claimed start may exclude only its own already-counted reservation.
    func hasIndependentWorkAdmissionCapacity(excludingOwnReservation: Bool) -> Bool {
        let occupied = activeSubagentCount + pendingDelegationCount + activeIndependentWorkCount
            - (excludingOwnReservation ? 1 : 0)
        return state.settings.subagentCapacity.map { $0 > occupied } ?? true
    }

    func afterAssessment(_ findings: [OrchestrationFinding], generation expectedGeneration: Int) async {
        independentWorkReviewedTasks = Set(findings.filter {
            !$0.reason.isEmpty && $0.reason.count <= 4000 && !$0.summary.isEmpty && $0.summary.count <= 4000
        }.map { OrchestrationTaskID(rawValue: $0.taskID) })
        prepareIndependentWorkFindings(findings)
        markActionKinds(findings)
        holdProtectedAnswers(findings)
        recordQuestions(findings)
        trimJournal()
        await processIndependentWork(generation: expectedGeneration)
        if state.settings.mode == .steer {
            await deliverPrepared(generation: expectedGeneration)
            return
        }
        guard state.settings.mode == .suggest else { return }
        let proposed = state.journal.filter { $0.deliveryState == .proposed }
        let automatic: Set<OrchestrationActionKind> = Set(
            [
                state.settings.answersQuestionsAutomatically ? .answer : nil,
                state.settings.deliversCompletionAutomatically ? .completion : nil,
            ].compactMap(\.self),
        )
        for decision in proposed.reversed() where decision.actionKind.map(automatic.contains) == true {
            guard generation == expectedGeneration, !isPaused else { return }
            await deliver(decision.actionID, generation: expectedGeneration)
        }
        guard state.settings.delegatesAutomatically else { return }
        for decision in proposed.reversed()
            where decision.actionKind == .delegation && (freeSubagentCapacity.map { $0 > 0 } ?? true) {
            guard generation == expectedGeneration, !isPaused else { return }
            await deliver(decision.actionID, generation: expectedGeneration)
        }
    }

    /// Each package has its own reserved task/intent; an unresolved parent message still holds both.
    func prepareIndependentWorkFindings(_ findings: [OrchestrationFinding]) {
        for finding in findings {
            let id = OrchestrationTaskID(rawValue: finding.taskID)
            guard let task = state.tasks.first(where: { $0.id == id && !$0.isArchived }),
                  let review = independentWorkAssessments[id], review.revision == task.snapshot.revision,
                  task.snapshot.independentWorkReviewKey != review.key,
                  let snapshot = snapshots[id], independentWorkReviewKey(task, snapshot: snapshot) == review.key,
                  let delegation = finding.delegation, finding.wrapUp != true, finding.answersQuestion != true,
                  finding.userQuestion == nil, !finding.reason.isEmpty, finding.reason.count <= 4000,
                  let proposal = finding.proposal, !proposal.isEmpty, proposal.count <= 6000, !finding.evidence.isEmpty,
                  !state.journal.contains(where: {
                      $0.taskID == id && $0.independentWork == nil && !$0.deliveryState.isResolved
                  }) else { continue }
            let packages = [delegation.independentWork, delegation.additionalIndependentWork].compactMap(\.self)
            for (slot, work) in packages.enumerated() where work.isValid {
                guard !state.journal.contains(where: {
                    $0.taskID == id && $0.independentWork?.packageIndex == slot && $0.deliveryState == .proposed
                }), slot == 0 || work != packages.first else { continue }
                appendIndependentWork(work, slot: slot, finding: finding, task: task, snapshot: snapshot)
            }
        }
    }

    private func appendIndependentWork(
        _ work: OrchestrationIndependentWork, slot: Int, finding: OrchestrationFinding,
        task: OrchestrationTask, snapshot: OrchestrationRuntimeSnapshot,
    ) {
        let evidence = finding.evidence.prefix(8).map {
            OrchestrationEvidenceReference(
                reference: task.source.reference,
                summary: String($0.prefix(1000)),
                recordedAt: snapshot.capturedAt,
            )
        }
        var decision = Self.withDelegation(OrchestrationDecision(
            taskID: task.id, target: snapshot.identity, sourceRevision: task.snapshot.revision,
            taskInstructionRevision: task.instructionRevision, policyRevision: state.settings.policy.version,
            mode: state.settings.mode, proposal: finding.proposal ?? "", reason: finding.reason,
            deliveryState: .proposed,
            evidence: evidence, createdAt: Date(), updatedAt: Date(),
        ), finding: finding)
        decision.independentWork = .init(reviewKey: "unbound", work: work, packageIndex: slot)
        decision.actionKind = .delegation
        state.journal.append(decision)
    }

    func hasIndependentWorkSource(_ task: OrchestrationTask, snapshot: OrchestrationRuntimeSnapshot) -> Bool {
        ["active", "idle"].contains(snapshot.status) && snapshot.questionOccurrenceID == nil && !Self
            .asksForUser(snapshot)
            &&
            (snapshot
                .goalStatus == "active" || (task.source.kind == .explicitInstruction && snapshot.goalStatus == nil))
    }

    /// The first review of a running turn may split work, but cannot unlock ordinary parent interventions.
    func complexityReviewFindings(
        _ findings: [OrchestrationFinding], assessed: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
    ) -> [OrchestrationFinding] {
        findings.compactMap { finding in
            let id = OrchestrationTaskID(rawValue: finding.taskID)
            guard let snapshot = assessed[id] else { return nil }
            guard snapshot.activeTurnID != nil, !Self.asksForUser(snapshot) else { return finding }
            guard needsIndependentWorkReview(id, snapshot: snapshot) else { return nil }
            var bounded = finding
            let independent = (finding.delegation?.independentWork != nil
                || finding.delegation?.additionalIndependentWork != nil) && finding.wrapUp != true
                && finding.answersQuestion != true && finding.userQuestion == nil
            bounded.delegation = independent ? finding.delegation : nil
            bounded.proposal = independent ? finding.proposal : nil
            bounded.model = nil
            bounded.effort = nil
            bounded.effectiveActionIDs = nil
            bounded.wrapUp = false
            bounded.answersQuestion = false
            bounded.userQuestion = nil
            bounded.userQuestionReason = nil
            bounded.suggestedOptions = nil
            bounded.status = state.tasks.first { $0.id == id }?.snapshot.status ?? .unknown
            return bounded
        }
    }

    /// The coordinator's yes to production, deploy, infrastructure, a push to main or publishing
    /// never goes out, in any mode; `recordQuestions` hands the question to the user instead.
    func holdProtectedAnswers(_ findings: [OrchestrationFinding]) {
        for finding in findings where finding.isProtectedAnswer(publishingStrictly: publishesStrictly(finding)) {
            let taskID = OrchestrationTaskID(rawValue: finding.taskID)
            guard let index = state.journal.lastIndex(where: { $0.taskID == taskID }),
                  state.journal[index].deliveryState == .proposed
            else { continue }
            state.journal[index].deliveryState = .cancelled
            state.journal[index].outcome =
                "Geschützter Bereich (Produktion, Deploy, Infrastruktur, main oder Veröffentlichen): an den Nutzer."
            OrchestrationLog.logger.notice("coordinator answer held: protected ground goes to the user")
        }
    }

    /// A project-independent chat (ADR 0026): any publishing wording is the user's there.
    func publishesStrictly(_ finding: OrchestrationFinding) -> Bool {
        guard let guardsPublishingStrictly,
              let task = state.tasks.first(where: { $0.id.rawValue == finding.taskID })
        else { return false }
        let sessions = (task.responsibleSession.map { [$0] } ?? []) + task.involvedSessions
        return sessions.contains { guardsPublishingStrictly($0.sessionID) }
    }

    /// A wrap-up request wins over a delegation for the same task: finishing beats more work.
    private func markActionKinds(_ findings: [OrchestrationFinding]) {
        for finding in findings {
            let kind: OrchestrationActionKind? = if finding.answersQuestion == true {
                .answer
            } else if finding.wrapUp == true {
                .completion
            } else {
                finding.delegation != nil ? .delegation : nil
            }
            guard let kind else { continue }
            let taskID = OrchestrationTaskID(rawValue: finding.taskID)
            guard let index = state.journal.lastIndex(where: { $0.taskID == taskID }),
                  state.journal[index].deliveryState == .proposed
            else { continue }
            state.journal[index].actionKind = kind
        }
    }
}

extension OrchestrationPrompt {
    /// Live, so it follows the task data instead of the cached rules (`OrchestrationPrompt.make`).
    static func activeSubagents(_ state: OrchestrationState) -> Int {
        state.tasks.reduce(0) { total, task in
            task.isArchived ? total : total + (task.snapshot.subagents?.items.count { $0.status == "active" } ?? 0)
        }
    }

    static func delegationSection(_ state: OrchestrationState) -> String {
        """
        \(independentSessionSection(state))
        Delegation: Nutze native Subagenten aktiv, um große Ziele schneller abzuschließen. Prüfe
        für jede Aufgabe mit Status working, deren Ziel mehrere Teilbereiche umfasst und in deren
        Sitzung gerade kein Subagent aktiv ist (subagents ohne Status active), ob ein Paket ohne
        enge Kopplung parallel laufen kann: ein noch nicht umgesetzter, unabhängiger Teil des
        Ziels mit getrennten Dateien oder eine Recherche, die offene Umsetzungsarbeit entblockt.
        Delegiere nie zusätzliche Prüf-, Test- oder Review-Runden. Gibt es ein solches Paket, ist eine
        Delegation einem Verzicht auf Eingriff vorzuziehen. Schreibe dann in proposal, dass die
        Projektsitzung dafür einen nativen Subagenten startet: Auftrag, relevante Quellen,
        Abnahmekriterien, eigene Dateien (getrennte Schreibgrenzen), Nicht-Ziele, Prüfbudget,
        Stop-Bedingung und die erwartete kompakte Rückgabe mit Status (Erfolg, Fehler,
        Zeitüberschreitung, Abbruch), Pfad und nächstem Schritt; die Sitzung integriert und prüft
        das Ergebnis selbst. Prüfbudget: \(OrchestratorActions.riskRule) Setze delegation mit kurzem Titel sowie
        Modell und Effort für den Subagenten aus dem verfügbaren Accountkatalog; beachte explizite
        Nutzervorgaben und unterstützte Denkstufen. Keine Modellnamen oder Preise erfinden und die
        Hauptsession deshalb nicht umstellen. Höchstens eine neue Delegation pro Aufgabe und Bewertung.
        Keine festen Cockpit-Grenzen pro Sitzung oder maschinenweit.
        Reale Maschinenressourcen, Accountkontingent, Stopps und getrennte Schreibgrenzen bleiben bindend.
        Bei Blockaden, kurz vor Abschluss, bei wrapUp oder ohne unabhängiges Paket: delegation null.
        """
    }

    static let completionSection = """
    Abschlusskontrolle (wichtigste Aufgabe): Achte darauf, dass Ziele tatsächlich abgeschlossen
    werden und nicht endlos weiter iteriert wird. Vergleiche für jede aktive Aufgabe die
    ausdrücklichen Anforderungen und Abnahmekriterien mit den Belegen. Setze wrapUp true und
    schlage einen Abschluss vor, wenn (a) alle Kriterien belegt erfüllt sind und die Sitzung
    dennoch weiter prüft, poliert oder erweitert, oder (b) die Sitzung wiederholt Tests, Builds,
    Audits oder Reviews ohne neue inhaltliche Änderung oder neuen Befund ausführt, oder (c) der
    Verbrauch (nativeGoalUsage) im Verhältnis zum erkennbaren Fortschritt deutlich steigt. Der
    Abschlussvorschlag nennt die erfüllten Kriterien, höchstens die wirklich noch offenen
    Punkte als letzte gezielte Schritte, und fordert dann: Checkpoint/Doku aktualisieren,
    committen, keine weiteren Prüfrunden, das native Goal als erreicht abschließen und kurz
    berichten. Echte externe Blockaden (Freigaben, Konten, Zahlungen) werden benannt und nicht
    weiter umgangen; das unerfüllte Goal bleibt erhalten und wird nicht als erreicht markiert. Verlange keine
    zusätzlichen Tests, wenn die vorhandenen Belege die Kriterien bereits abdecken. Prüftiefe
    nach Risiko: Nur Auth, Migrationen, Zahlungen, Deploys und Irreversibles rechtfertigen
    breitere Tests und ein unabhängiges Review; sonst genügt die günstigste verlässliche
    Prüfung. Die Grenze von höchstens zwei Review-Runden gilt je abgegrenztem Implementierungspaket,
    nicht über die gesamte Session oder das Goal. Weitere Runden brauchen eine materielle Korrektur
    oder einen offenen Befund; danach wird abgeschlossen oder ein Blocker gemeldet.
    Ein neues reviewpflichtiges Paket braucht sein eigenes Review; frühere Pakete verbrauchen sein Budget nicht.
    Sonst wrapUp false.
    Claude-Kacheln (configuredProvider claude) haben kein natives Goal, sondern ein eigenes /goal:
    goalStatus active heißt, es läuft; ein Abschluss bittet die Sitzung, Ergebnis und Checkpoint
    zu melden, dann beendet Claudes eigene Prüfung das Ziel. Bei goalStatus none oder complete
    läuft kein Ziel: kein wrapUp und keine Bitte, ein natives Goal abzuschließen oder zu pausieren.
    Session-Lebenszyklus: Nach belegtem Abschluss, Ergebnisübernahme und erfülltem nativen Goal
    schließt der Orchestrator oder zuständige Lead die Session bewusst mit kachel_schliessen.
    Neue unabhängige Aufgaben erhalten eine neue Session und ein eigenes Goal mit frischem Kontext.
    Bestehende Follow-ups desselben offenen Auftrags bleiben bei seiner Session, keine Duplikate.
    Inaktive Sessions mit unerfülltem Ziel bleiben deaktiviert im Raster; keine timerbedingte Schließung.
    """
}
