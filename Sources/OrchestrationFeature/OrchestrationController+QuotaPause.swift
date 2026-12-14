import CoreDomain
import CryptoKit
import Foundation

extension OrchestrationController {
    func protectGoalForQuota(_ context: OrchestrationSessionContext, reserve: OrchestrationAccountReserve) async {
        guard quotaCoordinator.beginPausing(context.identity) else { return }
        defer { quotaCoordinator.endPausing(context.identity) }
        var actionID: UUID?
        do {
            try requireQuotaPermission(context, reserve: reserve)
            let snapshot = try await runtime.snapshot(for: context)
            guard snapshot.goalStatus == "active", let createdAt = snapshot.nativeGoalCreatedAt,
                  let task = state.tasks.first(where: { !$0.isArchived && $0.responsibleSession == context.identity }),
                  !state.journal.contains(where: {
                      $0.target.accountID == context.identity.accountID
                          && $0.target.threadID == context.identity.threadID
                          && $0.actionKind == .quotaPause && !$0.deliveryState.isResolved
                  }) else { return }
            try requireQuotaPermission(context, reserve: reserve)
            let decision = quotaPauseDecision(task: task, snapshot: snapshot, reserve: reserve)
            actionID = decision.actionID
            state.journal.append(decision)
            try await persist()
            try requireQuotaPermission(context, reserve: reserve)
            let paused = try await runtime
                .pauseGoalForQuota(for: context, expectedGoalCreatedAt: createdAt) { [weak self] in
                    guard let self else { throw OrchestrationError.permissionChanged }
                    try await requireQuotaPermission(context, reserve: reserve)
                }
            let proof = try await confirmedQuotaPauseProof(snapshot, paused: paused, context: context)
            recordQuotaPause(decision.actionID, paused: paused, proof: proof)
            try await persist()
        } catch {
            if let actionID {
                changeDecision(actionID) { $0.deliveryState = .unknown; $0.outcome = error.localizedDescription }
                do { try await persist() } catch { fail(error) }
            }
            notice = error.localizedDescription
        }
    }

    private func recordQuotaPause(_ actionID: UUID, paused: Bool, proof: OrchestrationQuotaPauseProof?) {
        changeDecision(actionID) {
            $0.confirmedQuotaPause = proof
            $0.deliveryState = paused ? .effective : .cancelled
            $0.outcome = paused
                ? String(localized: "Natives Goal pausiert; Ziel und Nutzung erhalten.", bundle: .main)
                : String(localized: "Das native Goal ist nicht mehr aktiv; keine Änderung nötig.", bundle: .main)
        }
    }

    private func confirmedQuotaPauseProof(
        _ before: OrchestrationRuntimeSnapshot, paused: Bool, context: OrchestrationSessionContext,
    ) async throws -> OrchestrationQuotaPauseProof? {
        guard paused, let createdAt = before.nativeGoalCreatedAt, let objective = before.goal,
              let usage = before.nativeGoalUsage else { return nil }
        let after = try await runtime.snapshot(for: context)
        guard after.identity == before.identity, after.goalStatus == "paused",
              after.nativeGoalCreatedAt == createdAt, after.goal == objective,
              let afterUsage = after.nativeGoalUsage, afterUsage.tokenBudget == usage.tokenBudget else {
            throw OrchestrationError.stale
        }
        return .init(
            createdAt: createdAt,
            objectiveSHA256: SHA256.hash(data: Data(objective.utf8)).map { String(format: "%02x", $0) }.joined(),
            tokenBudget: usage.tokenBudget,
        )
    }

    /// Provenance only: the caller still owns the current transfer, STOP, pause, input and lease fences.
    public func confirmedQuotaPause(
        for identity: OrchestrationSessionIdentity, goal: OrchestrationQuotaPauseProof,
    ) -> OrchestrationDecision? {
        state.journal.last {
            $0.target == identity && $0.actionKind == .quotaPause && $0.deliveryState == .effective
                && $0.nativeGoalCreatedAt == goal.createdAt && $0.confirmedQuotaPause == goal
                && $0.outcome?.hasPrefix(Self.quotaResumeMarker) != true
        }
    }

    /// Consumes the provenance once the original goal is active again elsewhere, so neither the
    /// old account's quota return nor a later failover can reuse this pause.
    public func consumeQuotaPause(_ actionID: UUID) async {
        guard state.journal.contains(where: {
            $0.actionID == actionID && $0.actionKind == .quotaPause && $0.deliveryState == .effective
                && $0.outcome?.hasPrefix(Self.quotaResumeMarker) != true
        }) else { return }
        changeDecision(actionID) {
            $0.outcome = Self.quotaResumeMarker + " " + String(
                localized: "Kontingent wieder verfügbar, Goal fortgesetzt.", bundle: .main,
            )
        }
        do { try await persist() } catch { fail(error) }
    }

    /// Another path resumed this exact goal writer (Cockpit or MCP goal action, another client),
    /// so its earlier automatic pause can no longer explain any later pause.
    func consumeQuotaPauses(observedActive snapshot: OrchestrationRuntimeSnapshot) async {
        guard snapshot.goalStatus == "active" else { return }
        let resumed = state.journal.filter {
            $0.target == snapshot.identity && $0.actionKind == .quotaPause && $0.deliveryState == .effective
                && $0.outcome?.hasPrefix(Self.quotaResumeMarker) != true
        }
        for decision in resumed {
            await consumeQuotaPause(decision.actionID)
        }
    }

    private func quotaPauseDecision(
        task: OrchestrationTask, snapshot: OrchestrationRuntimeSnapshot, reserve: OrchestrationAccountReserve,
    ) -> OrchestrationDecision {
        var decision = OrchestrationDecision(
            taskID: task.id, target: snapshot.identity, sourceRevision: task.snapshot.revision,
            taskInstructionRevision: task.instructionRevision, policyRevision: state.settings.policy.version,
            mode: state.settings.mode,
            proposal: String(localized: "Native Goal-Fortsetzung wegen Kontingentreserve pausieren.", bundle: .main),
            reason: String(
                localized: "Reserve von \(reserve.remainingPercent) % durch frische Nutzung bestätigt.",
                bundle: .main,
            ),
            deliveryState: .sending,
            evidence: [.init(reference: task.source.reference, summary: snapshot.goal, recordedAt: Date())],
            createdAt: Date(), updatedAt: Date(),
        )
        decision.actionKind = .quotaPause
        decision.nativeGoalCreatedAt = snapshot.nativeGoalCreatedAt
        return decision
    }

    func reconcileQuotaPause(_ decision: OrchestrationDecision, context: OrchestrationSessionContext) async throws {
        let snapshot = try await runtime.snapshot(for: context)
        guard state.settings.selectedSessions.contains(context.identity), contexts[context.identity] == context,
              state.journal.first(where: { $0.actionID == decision.actionID })?.deliveryState == .unknown
        else { return }
        changeDecision(decision.actionID) {
            if let expected = decision.nativeGoalCreatedAt, snapshot.goalStatus == "paused",
               snapshot.nativeGoalCreatedAt == expected {
                $0.deliveryState = .effective
                $0.outcome = String(localized: "Natives Goal ist pausiert; keine erneute Zustellung.", bundle: .main)
            } else {
                $0.outcome = String(
                    localized: "Goal-Pause nicht eindeutig bestätigt; keine erneute Zustellung.",
                    bundle: .main,
                )
            }
        }
        try await persist()
    }
}
