import CoreDomain
import CryptoKit
import Foundation

extension OrchestrationController {
    var independentWorkIsAuthorized: Bool {
        workAllowed() && !isPaused && state.settings.enabled && state.settings.mode == .steer
            && state.settings.confirmsYesNoAutomatically && state.settings.delegatesAutomatically
    }

    func independentWorkReviewKey(
        _ task: OrchestrationTask, snapshot: OrchestrationRuntimeSnapshot,
        excludingReservation actionID: UUID? = nil,
        reviewContext: IndependentWorkReviewContext? = nil,
    ) -> String? {
        let isSelected = reviewContext?.selectedSessions.contains(snapshot.identity)
            ?? state.settings.selectedSessions.contains(snapshot.identity)
        guard independentWorkIsAuthorized, !task.isArchived, !task.source.goal.isEmpty,
              hasIndependentWorkSource(task, snapshot: snapshot), task.responsibleSession == snapshot.identity,
              isSelected,
              let context = contexts[snapshot.identity], context.identity == snapshot.identity else { return nil }
        let encoder = Self.sortedKeyEncoder
        guard let identity = try? encoder.encode(snapshot.identity),
              let permissions = try? encoder.encode(context.permissions),
              let strategy = try? encoder.encode(task.modelStrategy),
              let configured = try? encoder.encode(context.model) else { return nil }
        let fields = [
            "independent-review/v2", identity.base64EncodedString(), task.source.kind.rawValue,
            task.source.reference, task.source.goal, String(task.source.nativeGoalCreatedAt ?? -1),
            task.instructionRevision?.uuidString ?? "", String(state.settings.policy.version),
            state.settings.policy.text, reviewContext?.standingInstructionText ?? standingInstruction(),
            context.workingDirectory.path,
            permissions.base64EncodedString(), strategy.base64EncodedString(), configured.base64EncodedString(),
            String(independentWorkExecutor != nil),
            independentWorkReassessmentEvidence(
                for: task.id, excludingReservation: actionID, reviewContext: reviewContext,
            ),
        ]
        guard let data = try? encoder.encode(fields) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func needsIndependentWorkReview(
        _ id: OrchestrationTaskID, snapshot: OrchestrationRuntimeSnapshot,
        reviewContext: IndependentWorkReviewContext? = nil,
    ) -> Bool {
        guard let task = task(for: id),
              let key = independentWorkReviewKey(task, snapshot: snapshot, reviewContext: reviewContext)
        else { return false }
        return task.snapshot.independentWorkReviewKey != key
    }

    /// Completed turns plus a running master goal's one first complexity review; other running turns wait.
    func assessableTurns(
        _ changed: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
    ) -> [OrchestrationTaskID: OrchestrationRuntimeSnapshot] {
        var reviewContext: IndependentWorkReviewContext?
        return changed.filter { id, snapshot in
            if snapshot.activeTurnID == nil || Self.asksForUser(snapshot) {
                return true
            }
            guard independentWorkIsAuthorized else { return false }
            let context = reviewContext ?? makeIndependentWorkReviewContext()
            reviewContext = context
            return needsIndependentWorkReview(id, snapshot: snapshot, reviewContext: context)
        }
    }

    /// Explicit valid no-split findings also count; missing/invalid findings remain unreviewed.
    func finishIndependentWorkReviews() {
        defer { independentWorkAssessments = [:] }
        guard independentWorkIsAuthorized, !independentWorkReviewedTasks.isEmpty,
              !independentWorkAssessments.isEmpty else { return }
        let reviewContext = makeIndependentWorkReviewContext()
        var updates: [(index: Int, key: String)] = []
        for taskID in independentWorkReviewedTasks {
            guard let review = independentWorkAssessments[taskID],
                  let index = taskIndex(for: taskID) else { continue }
            let task = state.tasks[index]
            guard task.snapshot.revision == review.revision,
                  let snapshot = snapshots[taskID],
                  independentWorkReviewKey(task, snapshot: snapshot, reviewContext: reviewContext) == review.key
            else { continue }
            updates.append((index: index, key: review.key))
        }
        for update in updates {
            state.tasks[update.index].snapshot.independentWorkReviewKey = update.key
        }
    }

    func processIndependentWork(generation expected: Int) async {
        let reviews = independentWorkAssessments
        defer { independentWorkAssessments = [:] }
        let actions = state.journal.filter { $0.independentWork != nil && $0.deliveryState == .proposed }
        for decision in actions {
            if decision.actionKind != .delegation {
                changeDecision(decision.actionID) { $0.independentWork = nil }
                continue
            }
            await executeIndependentWork(decision, reviews: reviews, generation: expected)
        }
        if generation == expected, !Task.isCancelled {
            finishIndependentWorkReviews()
            do { try await persist() } catch { fail(error) }
        }
        await reconcileIndependentWork(generation: expected)
    }

    private func executeIndependentWork(
        _ decision: OrchestrationDecision,
        reviews: [OrchestrationTaskID: (key: String, revision: Int)], generation expected: Int,
    ) async {
        var started = false
        do {
            guard let executor = independentWorkExecutor else { throw OrchestrationError.unavailable }
            let (prepared, context) = try await prepareIndependentWork(decision, reviews: reviews, generation: expected)
            let operation = prepared
            let authorize: @MainActor @Sendable () throws -> Void = { [weak self] in
                guard let self else { throw OrchestrationError.permissionChanged }
                try requireIndependentWork(operation, context: context, generation: expected)
            }
            try authorize()
            started = true
            let receipt = try await executor(operation, context, authorize)
            try authorize()
            try recordIndependentWorkReceipt(receipt, decision: operation)
        } catch {
            changeDecision(decision.actionID) {
                $0.deliveryState = .notRequested
                $0.independentWork?.state = started ? .unknown : .cancelled
                $0.outcome = started ? "Workerstart ungeklärt; nur denselben Intent abgleichen. " + error
                    .localizedDescription
                    : "Unabhängiger Sessionstart nicht ausgeführt (unsupported/abgelehnt): " + error
                    .localizedDescription
            }
            notice = error.localizedDescription
        }
    }

    private func prepareIndependentWork(
        _ decision: OrchestrationDecision,
        reviews: [OrchestrationTaskID: (key: String, revision: Int)], generation expected: Int,
    ) async throws -> (OrchestrationDecision, OrchestrationSessionContext) {
        guard let task = task(for: decision.taskID),
              let snapshot = snapshots[task.id], let context = contexts[decision.target],
              let review = reviews[task.id], review.revision == task.snapshot.revision,
              review.key == independentWorkReviewKey(task, snapshot: snapshot),
              decision.delegationModel != nil, decision.delegationReasoningEffort != nil,
              let work = decision.independentWork?.work,
              work.isValid else { throw OrchestrationError.invalidAssessment }
        guard !state.journal.contains(where: {
            $0.actionID != decision.actionID && $0.independentWork?.reviewKey == review.key
                && $0.independentWork?.packageIndex == decision.independentWork?.packageIndex
        }) else { throw OrchestrationError.stale }
        var prepared = decision
        prepared.independentWork = .init(
            reviewKey: review.key,
            work: work,
            packageIndex: decision.independentWork?.packageIndex ?? 0,
        )
        try requireIndependentWork(prepared, context: context, generation: expected)
        var childSettings = prepared
        childSettings.independentWork = nil
        try await validateDelegationModel(childSettings, snapshot: snapshot)
        prepared.independentWork?.state = .unknown
        changeDecision(prepared.actionID) {
            $0.independentWork = prepared.independentWork
            $0.deliveryState = .notRequested // No parent input: never reconcile against the parent's messages.
        }
        try await persist()
        return (prepared, context)
    }

    private func requireIndependentWork(
        _ decision: OrchestrationDecision, context: OrchestrationSessionContext, generation expected: Int,
    ) throws {
        try Task.checkCancellation()
        guard independentWorkIsAuthorized, let intent = decision.independentWork,
              let task = task(for: decision.taskID),
              let snapshot = snapshots[task.id], contexts[decision.target] == context
        else { throw OrchestrationError.permissionChanged }
        let ownsReservation = state.journal.first(where: { $0.actionID == decision.actionID })
            .flatMap(\.independentWork).map(reservesIndependentWorkCapacity) ?? false
        guard intent.reviewKey == independentWorkReviewKey(
            task, snapshot: snapshot, excludingReservation: ownsReservation ? decision.actionID : nil,
        ),
            snapshot
            .goalStatus == "active" || (task.source.kind == .explicitInstruction && snapshot.goalStatus == nil),
            ["active", "idle"].contains(snapshot.status), snapshot.questionOccurrenceID == nil,
            !Self.asksForUser(snapshot),
            hasIndependentWorkAdmissionCapacity(excludingOwnReservation: ownsReservation)
        else { throw OrchestrationError.permissionChanged }
        try requirePermission(decision, task: task, generation: expected)
        try holdForUser(decision, userInitiated: false)
        if task.modelStrategy.kind == .fixed {
            let fixed = task.modelStrategy.selection ?? context.model
            if let selected = task.modelStrategy.selection, let configured = context.model {
                guard selected.model == configured.model, selected.reasoningEffort == configured.reasoningEffort,
                      selected.effectiveProvider == configured.effectiveProvider else {
                    throw OrchestrationError.modelUnavailable
                }
            }
            guard let fixed, decision.delegationModel?.model == fixed.model,
                  decision.delegationReasoningEffort == fixed.reasoningEffort else {
                throw OrchestrationError.modelUnavailable
            }
        }
    }

    /// Read-only recovery; never re-executes a sending/unknown intent, including after restart.
    func reconcileIndependentWork(generation expected: Int) async {
        guard let reconcile = independentWorkReconciler else { return }
        let unresolved = state.journal.filter { $0.independentWork?.state == .unknown }
        independentWorkReconciledRevisions = independentWorkReconciledRevisions.filter { id, _ in
            unresolved.contains { $0.actionID == id }
        }
        for decision in unresolved {
            guard generation == expected, !Task.isCancelled else { return }
            let child = decision.independentWork?.receipt?.nativeInstruction.target.sessionID
            let snapshot = child
                .flatMap { id in liveSnapshots[id] ?? snapshots.values.first { $0.identity.sessionID == id } }
            if let revision = snapshot?.revision, independentWorkReconciledRevisions[decision.actionID] == revision {
                continue
            }
            do {
                guard let receipt = try await reconcile(decision), generation == expected else { continue }
                independentWorkReconciledRevisions[decision.actionID] = snapshot?.revision
                try recordIndependentWorkReceipt(receipt, decision: decision)
                try await persist()
            } catch { notice = error.localizedDescription }
        }
    }

    private func recordIndependentWorkReceipt(
        _ receipt: OrchestrationIndependentWorkReceipt, decision: OrchestrationDecision,
    ) throws {
        let native = receipt.nativeInstruction
        guard let intent = decision.independentWork, let plan = native.launchPlan,
              native.intentID == "worker-handoff:" + intent.handoffID,
              native.target.accountID == decision.target.accountID,
              native.target.projectID == decision.target.projectID,
              native.target.sessionID != decision.target.sessionID,
              plan.parentSessionID == decision.target.sessionID, plan.parentThreadID == decision.target.threadID,
              plan.parentAccountID == decision.target.accountID,
              native.observedThreadID != decision.target.threadID,
              plan.decisionID == decision.actionID, plan.requestedGoalDigest != nil,
              plan.model == decision.delegationModel?.model,
              plan.reasoningEffort == decision.delegationReasoningEffort
        else { throw OrchestrationError.invalidAssessment }
        changeDecision(decision.actionID) {
            $0.independentWork?.receipt = receipt
            $0.independentWork?.state = receipt.hasOwnGoal ? .goalConfirmed : .unknown
            $0.deliveryState = .notRequested
            $0.outcome = "Unabhängige Session: launch=\(native.launchState?.rawValue ?? "unknown"), "
                + "input=\(native.phase.rawValue), eigenes Goal=\(receipt.hasOwnGoal ? "nativ gelesen" : "unbelegt"). "
                + "Keine native Subagenten- oder Ergebnisaussage; angewandtes Modell unbelegt."
        }
    }
}

extension OrchestrationPrompt {
    static func independentSessionSection(_ state: OrchestrationState) -> String {
        guard state.settings.mode == .steer, state.settings.confirmsYesNoAutomatically,
              state.settings.delegatesAutomatically else { return "" }
        return """
        Automatische Masterziel-Aufteilung: Prüfe einmal je neuem/angepasstem Goal, Auftrag und Policy die
        unabhängigen Teilbereiche. Bei echter Unabhängigkeit kann delegation.independentWork eine neue
        Cockpit-Session mit eigenem nativen Goal beauftragen; kein manuelles Splitkommando erforderlich.
        Nutze goal, instruction, sources, expectedReturn, writes und vollständigen contract mit abnahme,
        dateien (relative disjunkte Pfade), nicht_ziele, pruefbudget, stopp. Bis zu zwei unabhängige Pakete:
        independentWork und optional additionalIndependentWork, je mit eigenem Goal/Dateien; sonst null.
        Wähle delegation.model/effort aus dem Kindkatalog des gleichen Accounts. Bei fixed übernimmt das
        Kind genau die registrierte Nutzerauswahl; ausdrückliche ALL-Modell-/Effortvorgaben gehen immer vor.
        Nur im bestehenden Zielumfang, keine neuen Projekte, Accounts, Kundenaktionen, Audits oder Reviews.
        Ohne unabhängigen Teil: delegation null; parent_context oder unbekannte Absprachen bleiben beim
        Parent. Bei unabhängiger Session startet das Cockpit selbst sicher: proposal beschreibt den Auftrag,
        fordert den Parent aber nicht zusätzlich zum Start auf. Kein Textfallback bei fehlendem Executor.
        independentWork null behält die bestehende native Subagenten-Lane. Eine Cockpit-Session ist kein
        natives Kind. Eingang angenommen, eigenes Goal und fachliche Wirkung sind getrennte Belege.
        """
    }
}
