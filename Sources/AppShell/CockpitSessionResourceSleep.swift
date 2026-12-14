import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature
import os
import SessionFeature
import TerminalAPI

/// Keeps the cause of a failed sleep; the persisted record alone only says which effect began.
enum CockpitResourceSleepLog {
    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "resources")

    /// Logs type and case only: associated values may carry native server text with local paths.
    @MainActor
    static func failure(_ session: SessionID, stage: String, frontendEnded: Bool? = nil, _ error: any Error) {
        let resources = CockpitResourceComposition.shared, record = resources.sleeps[session]
        let state = record.map {
            "\($0.phase.rawValue)/\(frontendEnded ?? $0.frontendEnded)/\($0.backend.rawValue)"
        } ?? "none/\(frontendEnded ?? false)/unknown"
        let mirror = Mirror(reflecting: error)
        let detail = mirror.displayStyle == .enum ? mirror.children.first?.label ?? String(describing: error)
            : "\((error as NSError).domain)#\((error as NSError).code)"
        let line = "sleep \(stage) \(session.rawValue.uuidString) \(state): \(type(of: error)).\(detail)"
        // A protected session refusing sleep before any effect is routine; everything else is kept.
        let routine = (error as? CockpitResourceControlError) == .sleepProtected && frontendEnded == nil
            && !resources.blocksPassiveRestore(session)
        logger.log(level: routine ? .debug : .error, "\(line, privacy: .public)")
    }
}

/// This receipt admits only the known end of the original generation during one transaction.
@MainActor
final class CockpitSleepEffectReceipt {
    let runtime: WorkspaceSessionRuntime
    let frontend: TerminalProcessIdentity
    let inputGeneration: UInt64
    let frontendRevision: String
    let frontendProof: NativeProcessSleepProof
    var frontendStopBegan = false
    var backendStopBegan = false

    init(
        runtime: WorkspaceSessionRuntime, frontend: TerminalProcessIdentity, inputGeneration: UInt64,
        frontendRevision: String, frontendProof: NativeProcessSleepProof,
    ) {
        self.runtime = runtime; self.frontend = frontend; self.inputGeneration = inputGeneration
        self.frontendRevision = frontendRevision; self.frontendProof = frontendProof
    }
}

extension CockpitRootView {
    @discardableResult
    func sleepSessionForResources(_ session: WorkspaceSession, reason: SessionSleepReason) async -> Bool {
        guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return false }
        do {
            if session.isClaudeSession {
                return try await sleepClaudeForResources(session, reason: reason)
            }
            return try await CockpitTypingLock.tryRun(session.id) {
                let evidence = try await codexSleepEvidence(session)
                try await rememberSleepCompletion(evidence, session: session)
                guard let runtime = runtimeStore.runtime(for: session.id),
                      let revision = await NativeProcessRevision
                      .capture(processIdentifier: evidence.frontend.processIdentifier),
                      let proof = await Task.detached(priority: .utility, operation: {
                          NativeProcessSleepProof.capture(
                              processIdentifier: evidence.frontend.processIdentifier, expectedRevision: revision,
                          )
                      }).value,
                      let sleeping = orchestrationConnector as? any OrchestrationSessionSleeping else {
                    throw CockpitResourceControlError.sleepProtected
                }
                let receipt = CockpitSleepEffectReceipt(
                    runtime: runtime, frontend: evidence.frontend, inputGeneration: evidence.inputGeneration,
                    frontendRevision: revision, frontendProof: proof,
                )
                let validate = try codexSleepValidation(session, evidence: evidence, receipt: receipt, reason: reason)
                return try await commitCodexResourceSleep(
                    session, evidence: evidence, receipt: receipt, sleeping: sleeping, reason: reason,
                    validate: validate,
                )
            }
        } catch {
            CockpitResourceSleepLog.failure(session.id, stage: "attempt", error)
            return false
        }
    }

    private func codexSleepValidation(
        _ session: WorkspaceSession, evidence: CockpitSessionSleepEvidence, receipt: CockpitSleepEffectReceipt,
        reason: SessionSleepReason,
    ) throws -> SessionSleepTransaction.Validation {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        return { @MainActor in
            try requireSleepEffect(session, evidence: evidence, receipt: receipt, permit: permit)
            if !receipt.backendStopBegan {
                try await evidence.lease.validateBinding()
                guard let commands = sessionCommands, let thread = session.threadID else {
                    throw CockpitResourceControlError.sleepProtected
                }
                let requestedAt = Date()
                let observation = try await commands.observeCLI(
                    accountID: session.accountID, threadID: thread, nativeWorkLease: evidence.lease,
                )
                try await evidence.lease.validateBinding()
                guard SessionSleepEligibility.blocker(
                    anchor: evidence.anchor, observation: observation,
                    local: sleepProtection(
                        session,
                        holdingTypingLock: true,
                        ownsFrontendStop: receipt.frontendStopBegan,
                    ),
                    reason: reason, requestedReadAt: requestedAt,
                    quietPeriod: sleepQuietPeriod(for: session), ignoringWaitLoops: isBoundProjectLead(session),
                ) == nil else { throw CockpitResourceControlError.sleepProtected }
            }
            try requireSleepEffect(session, evidence: evidence, receipt: receipt, permit: permit)
        }
    }

    private func commitCodexResourceSleep(
        _ session: WorkspaceSession, evidence: CockpitSessionSleepEvidence, receipt: CockpitSleepEffectReceipt,
        sleeping: any OrchestrationSessionSleeping, reason: SessionSleepReason,
        validate: @escaping SessionSleepTransaction.Validation,
    ) async throws -> Bool {
        let record = try await SessionSleepTransaction.sleep(
            anchor: evidence.anchor, reason: reason, persist: CockpitResourceComposition.shared.persistSleep,
            validate: validate, stopFrontend: { authorization in
                receipt.frontendStopBegan = true
                return try await stopResourceFrontend(receipt, validate: authorization)
            }, stopBackend: { authorization in
                // The native port now owns live backend/generation/catalog revalidation.
                // Its authorization keeps local drafts, stops and owner claims protected after root exit.
                receipt.backendStopBegan = true
                let outcome: OrchestrationSessionSleepOutcome
                do {
                    outcome = try await sleeping.sleepSession(
                        context: evidence.context, completedTurnID: evidence.anchor.completedTurnID,
                        expectedGoal: evidence.observation.goal, authorize: authorization,
                    )
                } catch {
                    CockpitResourceSleepLog.failure(session.id, stage: "backend", frontendEnded: true, error)
                    throw error
                }
                switch outcome {
                case .ended: return .ended
                case .retainedShared: return .retainedShared
                }
            },
        )
        guard record.phase == .sleeping else { return false }
        CockpitPersistentTerminals.forgetConnection(for: session)
        receipt.runtime.requiresFreshLaunch = true
        CockpitRunningSessionMemory.record(previous: [session.id.rawValue], current: [])
        return true
    }

    func stopResourceFrontend(
        _ receipt: CockpitSleepEffectReceipt, validate: @escaping SessionSleepTransaction.Validation,
    ) async throws -> Bool {
        try await validate()
        let ended = await NativeProcessTermination.stop(
            processIdentifier: receipt.frontend.processIdentifier, expectedRevision: receipt.frontendRevision,
            authorizeAfterRootExit: true, authorize: { try await validate(); return true },
        )
        try await validate()
        guard ended else { return false }
        // The host attach client receives EOF after its original agent exits; never signal a replacement proxy.
        for _ in 0 ..< 10 where receipt.runtime.lifecycle.isRunning {
            try await Task.sleep(for: .milliseconds(50))
            try await validate()
        }
        let proof = receipt.frontendProof
        let treeEnded = await Task.detached(priority: .utility) { proof.hasEnded }.value
        try await validate()
        return treeEnded && !receipt.runtime.lifecycle.isRunning
    }

    private func requireSleepEffect(
        _ session: WorkspaceSession, evidence: CockpitSessionSleepEvidence, receipt: CockpitSleepEffectReceipt,
        permit: CockpitGlobalStopPermit,
    ) throws {
        try Task.checkCancellation()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        let local = sleepProtection(session, holdingTypingLock: true, ownsFrontendStop: receipt.frontendStopBegan)
        guard local.isComplete, workspaceSessions.contains(where: {
            $0.persistedReference.map { evidence.anchor.matches($0, provider: "codex") } == true
        }), runtimeStore.runtime(for: session.id) === receipt.runtime,
        receipt.runtime.lifecycle.userInputGeneration == receipt.inputGeneration,
        receipt.runtime.lifecycle.existingProcessIdentity == receipt.frontend
        || (receipt.frontendStopBegan && receipt.runtime.lifecycle.existingProcessIdentity == nil),
        orchestration?.currentContext(forSession: session.id) == evidence.context,
        local.blockers.isEmpty
        else { throw CockpitResourceControlError.sleepProtected }
    }
}
