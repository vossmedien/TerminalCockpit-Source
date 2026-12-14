import CoreDomain
import Foundation

extension OrchestrationController {
    /// The coordinator account an assessment may run on now; nil while paused, busy or in a 429 backoff.
    private func evaluationAccount() -> AccountID? {
        guard workAllowed(), !isPaused, !isEvaluating, queuedChatCount == 0, state.settings.enabled,
              let accountID = state.settings.orchestratorAccountID,
              !Self.rateLimitBackoffHolds(
                  rateLimited, accountID: effectiveCoordinatorAccount?() ?? accountID,
                  claude: usesClaudeCoordinator, now: Date(),
              ) else { return nil }
        return accountID
    }

    private func pausesAtTokenBudget() -> Bool {
        guard let budget = state.settings.tokenBudget, let used = state.tokensUsed, used >= budget else { return false }
        notice = String(
            localized: "Das Orchestrierungsbudget ist erreicht. Die Projektsitzungen laufen weiter.",
            bundle: .main,
        )
        isPaused = true
        return true
    }

    func evaluatePending() async {
        guard let accountID = evaluationAccount() else { return }
        // The account this run starts on: a 429 belongs to it even when the choice moves meanwhile (TC#94).
        let coordinatorAccount = effectiveCoordinatorAccount?() ?? accountID
        isEvaluating = true
        defer { isEvaluating = false }
        guard !pausesAtTokenBudget() else { return }
        let expectedGeneration = generation
        let quotaPermitted = await routineQuotaAllows(accountID)
        guard generation == expectedGeneration, !isPaused, !Task.isCancelled else { return }
        guard quotaPermitted else {
            notice = OrchestrationError.quotaRestricted.localizedDescription
            isPaused = true
            return
        }
        let batch = takePendingBatch()
        OrchestrationLog.logger.notice("evaluate \(batch.count, privacy: .public) pending tasks")
        var assessed: [OrchestrationTaskID] = []
        do {
            let refreshed = await refresh(batch, generation: expectedGeneration)
            let changed = await prefilter(assessableTurns(refreshed))
            guard generation == expectedGeneration, !Task.isCancelled else { return }
            try await persist()
            OrchestrationLog.logger
                .notice("refresh changed \(changed.count, privacy: .public) of \(batch.count, privacy: .public)")
            guard !changed.isEmpty else { return }
            assessed = Array(changed.keys)
            try await assess(changed, accountID: accountID, generation: expectedGeneration)
        } catch is CancellationError {
            // A user change invalidates this evaluation without restarting it.
        } catch let error as OrchestrationError
            where [.unavailable, .permissionChanged, .providerRateLimited].contains(error) {
            deferEvaluationError(
                error, batch: batch, assessed: assessed,
                coordinatorAccount: coordinatorAccount, expectedGeneration: expectedGeneration,
            )
        } catch {
            OrchestrationLog.logger.error("evaluation failed: \(error.localizedDescription, privacy: .public)")
            fail(error)
        }
    }

    private func deferEvaluationError(
        _ error: OrchestrationError, batch: [OrchestrationTaskID], assessed: [OrchestrationTaskID],
        coordinatorAccount: AccountID, expectedGeneration: Int,
    ) {
        // The coordinator is busy or briefly unreachable, or a session reconnected while the
        // assessment ran: the tasks are assessed again later instead of pausing the coordinator.
        // A 429 is the account's limit, not a coordinator failure: the account backs off and the
        // app's failover moves the coordinator (19.10.2026: paused every 8 minutes for hours).
        OrchestrationLog.logger.notice("evaluation deferred: \(error.localizedDescription, privacy: .public)")
        if error == .providerRateLimited {
            quotaCoordinator.recordRateLimit(accountID: coordinatorAccount, claude: usesClaudeCoordinator)
        }
        guard workAllowed(), generation == expectedGeneration, !Task.isCancelled else { return }
        // The refresh already stored the new revisions: mark what was being assessed so it is again.
        dependencyRefreshes.formUnion(assessed)
        let existingPending = Set(pending)
        pending.append(contentsOf: batch.filter { !existingPending.contains($0) })
    }

    /// The next tasks to assess. The round begins now: an answer the user gives in a session from here
    /// on is newer than what the round read (`OrchestrationUserAnswers.answeredSinceRound`).
    func takePendingBatch() -> [OrchestrationTaskID] {
        // Restore queues also contain disconnected originals. Read connected work first even
        // before lastCheckedAt exists and the separate attention timer can be armed.
        let queued = Set(pending), selected = Set(state.settings.selectedSessions)
        var connected: [OrchestrationTaskID] = [], urgent: [OrchestrationTaskID] = []
        for (index, task) in state.tasks.enumerated() where queued.contains(task.id) && !task.isArchived {
            guard let identity = task.responsibleSession, selected.contains(identity),
                  contexts[identity]?.identity == identity else { continue }
            connected.append(task.id)
            guard let snapshot = latestSnapshot(task: task.id, session: identity.sessionID),
                  snapshot.identity == identity else { continue }
            let assessmentMissing = persistedAssessedRevision(at: index) != snapshot.revision
                || dependencyRefreshes.contains(task.id)
            if Self.needsAttention(
                snapshot, assessmentMissing: assessmentMissing, isNativeGoal: task.source.kind == .nativeGoal,
            ) {
                urgent.append(task.id)
            }
        }
        prioritizePending(connected)
        prioritizePending(urgent)
        let batch = Array(pending.prefix(10))
        pending.removeFirst(batch.count)
        userAnswers.roundStartedAt = Date()
        return batch
    }

    private func assess(
        _ changed: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
        accountID: AccountID, generation expectedGeneration: Int,
    ) async throws {
        let revisions = Dictionary(uniqueKeysWithValues: changed.keys.compactMap { id in
            taskIndex(for: id).map { (id, state.tasks[$0].snapshot.revision) }
        })
        let prompt = try await makeAssessmentPrompt(changed)
        lastContextCharacters = prompt.count
        if !usesClaudeCoordinator {
            try requireQuotaAvailable(accountID)
        }
        let result = try await runCoordinator(
            .assessment, accountID: accountID, prompt: prompt, escalated: needsEscalation(Array(changed.keys)),
        ) { [weak self] in
            guard let self else { throw OrchestrationError.permissionChanged }
            try await authorizeEvaluation(accountID: accountID, generation: expectedGeneration)
        }
        guard generation == expectedGeneration, !isPaused, !Task.isCancelled else { return }
        evaluationCount += 1
        lastCheckedAt = Date()
        let bounded = complexityReviewFindings(result.findings, assessed: changed)
        do {
            let findings = try currentFindings(bounded, revisions: revisions)
            try apply(findings, snapshots: changed)
            settleOmittedDecisions(findings, assessed: changed, revisions: revisions)
            settleTriage(findings, assessed: changed, revisions: revisions)
        } catch {
            noteCoordinatorFailure()
            throw error
        }
        try await persist()
        if await pauseForBudget(after: result.tokensUsed) {
            return
        }
        await afterAssessment(bounded, generation: expectedGeneration)
    }

    /// Only finished turns are assessed: a running turn changes again when it ends and is assessed
    /// then. A turn that waits for the user is the exception, since it does not end by itself.
    static func completedTurns(
        _ changed: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
    ) -> [OrchestrationTaskID: OrchestrationRuntimeSnapshot] {
        changed.filter { $0.value.activeTurnID == nil || asksForUser($0.value) }
    }

    private func pauseForBudget(after reportedUsage: Int?) async -> Bool {
        guard let budget = state.settings.tokenBudget else { return false }
        let explanation: String
        if reportedUsage == nil {
            explanation = String(localized: "Tokenverbrauch nicht verfügbar. Orchestrierung pausiert.", bundle: .main)
        } else if let used = state.tokensUsed, used >= budget {
            explanation = String(
                localized: "Das Orchestrierungsbudget ist erreicht. Die Projektsitzungen laufen weiter.",
                bundle: .main,
            )
        } else {
            return false
        }
        await pause()
        notice = explanation
        return true
    }

    func updateTask(at index: Int, snapshot: OrchestrationRuntimeSnapshot) {
        let previousSource = state.tasks[index].source
        if let goal = snapshot.goal, let threadID = snapshot.identity.threadID {
            state.tasks[index].source = .init(
                kind: .nativeGoal, reference: "codex://thread/\(threadID)/goal",
                revision: snapshot.revision, goal: goal, nativeGoalCreatedAt: snapshot.nativeGoalCreatedAt,
            )
        } else if state.tasks[index].source.kind == .nativeGoal {
            state.tasks[index].source.goal = ""
        }
        if previousSource.goal != state.tasks[index].source.goal {
            invalidateTaskInstruction(at: index)
        }
        state.tasks[index].snapshot.lastRelevantChange = snapshot.recentMessages.last
        state.tasks[index].snapshot.subagents = snapshot.subagents
        refreshWorkPackageExecutions(parentTaskID: state.tasks[index].id, snapshot: snapshot)
        state.tasks[index].snapshot.blocker = nil
        for journalIndex in state.journal.indices where state.journal[journalIndex].taskID == state.tasks[index].id
            && state.journal[journalIndex].deliveryState == .proposed {
            settleOvertakenProposal(at: journalIndex, session: state.tasks[index].responsibleSession?.sessionID)
        }
    }

    func apply(
        _ findings: [OrchestrationFinding],
        snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
    ) throws {
        var seen = Set<UUID>()
        for finding in findings {
            let id = OrchestrationTaskID(rawValue: finding.taskID)
            guard seen.insert(finding.taskID).inserted, snapshots[id] != nil,
                  let index = liveTaskIndex(for: id),
                  let target = state.tasks[index].responsibleSession,
                  !finding.reason.isEmpty, finding.reason.count <= 4000, finding.summary.count <= 4000
            else {
                OrchestrationLog.logger.notice("unusable finding skipped")
                continue
            }
            let previousStatus = state.tasks[index].snapshot.status
            recordJudgement(finding, previous: state.tasks[index].snapshot, judged: snapshots[id], at: index)
            let evidence = finding.evidence.prefix(8).map {
                OrchestrationEvidenceReference(
                    reference: target.threadID ?? "",
                    summary: String($0.prefix(1000)),
                    recordedAt: snapshots[id]?.capturedAt ?? Date(),
                )
            }
            state.tasks[index].snapshot.evidence = evidence
            resolveEffects(finding, task: state.tasks[index], snapshot: snapshots[id])
            closeUnprovenInterventions(for: state.tasks[index])
            record(finding, task: state.tasks[index], target: target, evidence: evidence)
            if previousStatus != finding.status {
                enqueueDependents(of: id, excluding: Set(snapshots.keys))
            }
        }
    }

    func resolveEffects(
        _ finding: OrchestrationFinding,
        task: OrchestrationTask,
        snapshot: OrchestrationRuntimeSnapshot?,
    ) {
        guard let snapshot,
              finding.evidence.contains(where: { quote in
                  quote.count >= 16 && snapshot.recentMessages.contains { $0.contains(quote) }
              }) else { return }
        for id in finding.effectiveActionIDs ?? [] {
            guard let decision = state.journal.first(where: { $0.actionID == id }),
                  decision.taskID == task.id, decision.deliveryState == .accepted,
                  task.snapshot.revision > decision.sourceRevision else { continue }
            changeDecision(id) {
                $0.deliveryState = .effective
                $0.outcome = finding.summary
                $0.evidence = task.snapshot.evidence
            }
        }
    }

    func record(
        _ finding: OrchestrationFinding, task: OrchestrationTask,
        target: OrchestrationSessionIdentity, evidence: [OrchestrationEvidenceReference],
    ) {
        let proposal = finding.proposal?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard recordsProposal(proposal, for: task),
              !Self.closesMissingClaudeGoal(finding, snapshot: snapshots[task.id])
        else { return }
        let actionable = !proposal.isEmpty && proposal.count <= 6000 && !evidence.isEmpty
            && !state.journal.contains { $0.taskID == task.id && !$0.deliveryState.isResolved }
        state.journal.append(Self.withDelegation(OrchestrationDecision(
            taskID: task.id, target: target, sourceRevision: task.snapshot.revision,
            taskInstructionRevision: task.instructionRevision,
            policyRevision: state.settings.policy.version, mode: state.settings.mode,
            proposal: String(proposal.prefix(6000)), reason: finding.reason,
            intendedModel: finding.model.map { .init(model: $0, reasoningEffort: finding.effort) },
            configuredProvider: task.snapshot.configuredProvider,
            deliveryState: actionable && state.settings.mode != .observe ? .proposed : .notRequested,
            outcome: !proposal.isEmpty && evidence.isEmpty ? OrchestrationError.invalidAssessment
                .localizedDescription : nil,
            evidence: evidence, createdAt: Date(), updatedAt: Date(),
        ), finding: finding))
    }

    /// A wrap-up for a Claude tile whose `/goal` has ended or never ran has nothing to close.
    static func closesMissingClaudeGoal(_ finding: OrchestrationFinding, snapshot: OrchestrationRuntimeSnapshot?)
        -> Bool {
        guard finding.wrapUp == true, let snapshot,
              snapshot.configuredProvider == OrchestrationRuntimeSnapshot.claudeProvider
        else { return false }
        return ["none", "complete"].contains(snapshot.goalStatus ?? "")
    }
}
