import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// Reuses an observed managed context; binding a receipt must never start a second writer.
    func bindScheduledInstructionWork(_ record: NativeInstructionRecord) async -> OrchestrationWorkPackage? {
        let receipt = record.receipt
        guard let controller = orchestration, record.workDraft != nil,
              [.accepted, .resultSubmitted, .verified].contains(receipt.phase),
              let threadID = receipt.observedThreadID,
              let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
              session.accountID == receipt.target.accountID, session.projectID == receipt.target.projectID,
              session.threadID == threadID,
              receipt.target.threadID.map({ $0 == threadID }) ?? true,
              let context = controller.currentContext(forSession: session.id),
              context.identity.accountID == session.accountID, context.identity.projectID == session.projectID,
              context.identity.sessionID == session.id, context.identity.threadID == threadID,
              context.permissions == session.permissions,
              context.workingDirectory.standardizedFileURL.path == URL(fileURLWithPath: session.path)
              .standardizedFileURL.path
        else { return nil }
        if receipt.authorizationScope == "autonomous-worker", autonomousWorkDecision(record) == nil {
            return nil
        }
        if receipt.authorizationScope == WorkPackageInstruction.authorizationScope {
            return await controller.recordAcceptedWorkPackageDispatch(record, context: context)
        }
        return await controller.registerAcceptedInstructionWork(record, context: context)
    }

    /// Reconstructs the already claimed child contract, never a new worker or task identity.
    func autonomousWorkDecision(_ record: NativeInstructionRecord) -> OrchestrationDecision? {
        let receipt = record.receipt
        guard receipt.authorizationScope == "autonomous-worker", receipt.authorizationID == receipt.intentID,
              let decision = orchestration?.state.journal.first(where: {
                  guard let intent = $0.independentWork else { return false }
                  return intent.state != .cancelled && receipt.intentID == "worker-handoff:" + intent.handoffID
              }), decision.independentWork != nil,
              let action = try? Self.autonomousWorkerAction(decision), action.workDraft == record.workDraft,
              let plan = receipt.launchPlan, receipt.launchState == .bound,
              plan.contractDigest == (try? Self.workerContractDigest(action)),
              plan.decisionID == decision.actionID, plan.parentSessionID == decision.target.sessionID,
              plan.parentThreadID == decision.target.threadID, plan.parentAccountID == decision.target.accountID,
              receipt.target.accountID == decision.target.accountID,
              receipt.target.projectID == decision.target.projectID,
              receipt.target.sessionID != decision.target.sessionID,
              let goal = action.goal,
              plan.requestedGoalDigest == CockpitScheduledWorkerPayload.goalDigest(goal)
        else { return nil }
        return decision
    }

    /// Autonomous goals use their own exact launch contract, including bounded long objectives.
    func autonomousWorkerGoalIsObserved(_ record: NativeInstructionRecord) async throws -> Bool {
        guard let decision = autonomousWorkDecision(record), let intent = decision.independentWork,
              let threadID = record.receipt.observedThreadID, let commands = sessionCommands,
              let session = workspaceSessions.first(where: { $0.id == record.receipt.target.sessionID }),
              session.threadID == threadID, Self.plannedWorkerMatches(record.receipt, session: session)
        else { return false }
        let binding = SessionGoalBinding(session)
        let before = await nativeInstructionTarget(session)
        let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: threadID)
        let after = await nativeInstructionTarget(session)
        guard let createdAt = goal?.createdAt,
              createdAt >= Int64((record.receipt.launchBeganAt ?? record.receipt.queuedAt).timeIntervalSince1970),
              intent.receipt?.matchingGoalCreatedAt.map({ $0 == createdAt }) ?? true,
              let action = try? Self.autonomousWorkerAction(decision),
              goal?.objective == normalizedWorkerGoal(action.goal), before == after,
              workspaceSessions.contains(where: { binding.matches($0) }),
              let fresh = try await NativeInstructionJournal.shared.lookup(record.receipt.intentID),
              fresh == record, autonomousWorkDecision(fresh) != nil else { return false }
        return true
    }

    func instructionWorkerGoalIsObserved(_ record: NativeInstructionRecord) async throws -> Bool {
        if record.receipt.authorizationScope == "autonomous-worker" {
            return try await autonomousWorkerGoalIsObserved(record)
        }
        return try await scheduledWorkerGoalIsObserved(record)
    }
}
