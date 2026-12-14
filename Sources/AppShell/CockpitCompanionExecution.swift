import CompanionAPI
import CompanionFeature
import CoreDomain
import Foundation
import OrchestrationFeature

/// Carries only the existing channel authority and the caller's exact live source/stop/level fence.
@MainActor
struct CockpitCompanionExecution {
    enum Lifetime: Sendable {
        case wire
        case admitted
    }

    let permit: CompanionExecutionPermit
    let requiredLevel: CompanionAccessLevel
    let target: WorkspaceSession?
    let validateAccess: @Sendable () throws -> Void
    let stillCurrent: @MainActor @Sendable () -> Bool
    let lifetime: Lifetime
    /// Optional original F/B lease re-read for bound Companion operations.
    var validateNativeBinding: (@MainActor @Sendable () async throws -> Void)?

    init(
        permit: CompanionExecutionPermit, requiredLevel: CompanionAccessLevel, target: WorkspaceSession?,
        validateAccess: @escaping @Sendable () throws -> Void,
        lifetime: Lifetime = .wire,
        stillCurrent: @escaping @MainActor @Sendable () -> Bool,
        validateNativeBinding: (@MainActor @Sendable () async throws -> Void)? = nil,
    ) {
        self.permit = permit
        self.requiredLevel = requiredLevel
        self.target = target
        self.validateAccess = validateAccess
        self.lifetime = lifetime
        self.stillCurrent = stillCurrent
        self.validateNativeBinding = validateNativeBinding
    }

    func require() throws {
        try Task.checkCancellation()
        switch lifetime {
        case .wire: try permit.validate()
        case .admitted: try permit.validateAfterAdmission()
        }
        try validateAccess()
        guard !CockpitCompanion.shared.isPairing,
              CockpitCompanion.shared.level >= requiredLevel, stillCurrent() else {
            throw CompanionEnvelopeFailure.invalidIdentity
        }
    }

    func requireForEffect() async throws {
        try require()
        if let validateNativeBinding {
            try await validateNativeBinding()
        }
        try require()
    }

    func allows(_ receipt: NativeInstructionReceipt) -> Bool {
        guard isCurrent else { return false }
        guard let target else { return true }
        return receipt.target.sessionID == target.id && receipt.target.projectID == target.projectID
            && receipt.target.accountID == target.accountID && receipt.target.threadID == target.threadID
    }

    var isCurrent: Bool {
        (try? require()) != nil
    }

    var authorize: @Sendable () async throws -> Void {
        { try await requireForEffect() }
    }

    /// The enclosing command was checked before its wire lifetime elapsed. This only carries its
    /// exact transient permit through the current executor; pair revocation, access level, STOP,
    /// target and Goal checks still run before every effect.
    func admitted() throws -> Self {
        guard lifetime == .wire else { throw CompanionEnvelopeFailure.invalidIdentity }
        try permit.validate()
        try permit.validateAfterAdmission()
        return .init(
            permit: permit, requiredLevel: requiredLevel, target: target, validateAccess: validateAccess,
            lifetime: .admitted, stillCurrent: stillCurrent, validateNativeBinding: validateNativeBinding,
        )
    }

    func retainedForNativeInstruction() throws -> Self {
        try .init(
            permit: permit.retainForNativeInstruction(afterAdmission: lifetime == .admitted),
            requiredLevel: requiredLevel, target: target,
            validateAccess: validateAccess, lifetime: .admitted, stillCurrent: stillCurrent,
            validateNativeBinding: validateNativeBinding,
        )
    }

    /// Preserve source/target fences without capturing the enclosing command job's permit.
    func targeting(
        _ target: WorkspaceSession,
        stillCurrent targetIsCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
        validateNativeBinding targetBinding: (@MainActor @Sendable () async throws -> Void)? = nil,
    ) -> Self {
        let sourceIsCurrent = stillCurrent, sourceBinding = validateNativeBinding
        return .init(
            permit: permit, requiredLevel: .steer, target: target, validateAccess: validateAccess,
            lifetime: lifetime, stillCurrent: { sourceIsCurrent() && targetIsCurrent() },
            validateNativeBinding: {
                try await sourceBinding?()
                try await targetBinding?()
            },
        )
    }
}

extension CockpitRootView {
    func companionExecution(_ command: CompanionCommand) throws -> CockpitCompanionExecution {
        guard let native = CockpitCompanion.shared.bridge.executionPermit(kind: .command, id: command.commandID),
              native.authentication.requestID == command.commandID else {
            throw CompanionEnvelopeFailure.invalidIdentity
        }
        let requested = command.sessionID ?? command.questionID
            .flatMap { questionCenter.question(id: $0)?.sessionID.rawValue }
        let expected = requested.flatMap { id in workspaceSessions.first { $0.id.rawValue == id } }
        let stop = CockpitGlobalStopPolicy.shared.workPermit()
        // Same list as `permitsCompanionCommandDuringGlobalStop`: capturing writes one issue and starts no work.
        let mayStop = [.pauseSession, .pauseOrchestration, .cancelSessionSummary, .updateInboxDisposition, .captureTask]
            .contains(command.action.sessionAction)
        let operation = CockpitCompanionExecution(
            permit: native,
            requiredLevel: command.requiredLevel,
            target: expected,
            validateAccess: companionStorageAuthorization(stop: stop, mayStop: mayStop),
        ) {
            guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
                  mayStop || stop.map({ CockpitGlobalStopPolicy.shared.isCurrent($0) }) == true else { return false }
            if let expected {
                guard let current = workspaceSessions.first(where: { $0.id == expected.id }),
                      Self.sameCompanionInstructionBinding(expected, current) else { return false }
            } else if command.sessionID != nil {
                return false
            }
            return true
        }
        try operation.require()
        return operation
    }

    func companionVoiceExecution(_ requestID: UUID, targetID: UUID?) throws -> CockpitCompanionExecution {
        guard let native = CockpitCompanion.shared.bridge.executionPermit(kind: .voiceRequest, id: requestID),
              native.authentication.requestID == requestID,
              let stop = CockpitGlobalStopPolicy.shared.workPermit() else {
            throw CompanionEnvelopeFailure.invalidIdentity
        }
        let target = targetID.flatMap { id in workspaceSessions.first { $0.id.rawValue == id } }
        let operation = CockpitCompanionExecution(
            permit: native,
            requiredLevel: targetID == nil ? .answer : .steer,
            target: target,
            validateAccess: companionStorageAuthorization(stop: stop, mayStop: false),
        ) {
            guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
                  CockpitGlobalStopPolicy.shared.isCurrent(stop) else { return false }
            guard let target else { return targetID == nil }
            return workspaceSessions.first(where: { $0.id == target.id })
                .map { Self.sameCompanionInstructionBinding(target, $0) } == true
        }
        try operation.require()
        return operation
    }
}

extension CockpitRootView {
    func pauseFromCompanion(
        _ session: WorkspaceSession,
        execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
        let process = lifecycle?.processIdentifier
        // A Claude tile has no native goal to pause; without a running process there is nothing.
        if session.isClaudeSession, lifecycle?.isRunning != true {
            return .targetGone
        }
        do {
            try await execution.requireForEffect()
            if !session.isClaudeSession {
                guard let threadID = session.threadID, let sessionCommands else { return .targetGone }
                try await sessionCommands.pauseForWorkReserve(
                    accountID: session.accountID,
                    threadID: threadID,
                    authorize: execution.authorize,
                )
            }
            try await execution.requireForEffect()
            // The native pause suspended: interrupt only the frontend this command was meant for.
            guard runtimeStore.runtime(for: session.id)?.lifecycle === lifecycle,
                  lifecycle?.processIdentifier == process else { return .targetGone }
            _ = try await interruptRunningTurn(session, authorize: execution.authorize)
            return nil
        } catch {
            return .failed
        }
    }

    func resumeFromCompanion(
        _ session: WorkspaceSession,
        execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        // Resuming a paused goal is a Codex thread operation; a Claude tile takes a message instead.
        guard !session.isClaudeSession else { return .failed }
        guard let threadID = session.threadID, let sessionCommands else { return .targetGone }
        do {
            try await execution.requireForEffect()
            try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
            guard try await sessionCommands.resumePausedThreadGoal(
                accountID: session.accountID, threadID: threadID, origin: .user, authorize: execution.authorize,
            ) else { return .targetGone }
            try await execution.requireForEffect()
            confirmGoalResumeWhenPrompted(session.id, stillWanted: { execution.isCurrent })
            return nil
        } catch {
            return .failed
        }
    }

    /// Changing the mode pauses the coordinator internally; a running one is resumed afterwards.
    func setModeFromCompanion(_ raw: String, execution: CockpitCompanionExecution) async -> CompanionCommandResult
        .Reason? {
        guard execution.isCurrent, let orchestration,
              let mode = OrchestrationMode(rawValue: raw) else { return .malformed }
        let wasRunning = !orchestration.isPaused
        var settings = orchestration.state.settings
        settings.mode = mode
        guard await orchestration.updateSettings(settings, authorize: execution.authorize) else {
            return execution.isCurrent ? .failed : .notPermitted
        }
        guard execution.isCurrent else { return .notPermitted }
        if wasRunning {
            await resumeOrchestration(stillWanted: { execution.isCurrent })
        }
        guard orchestration.state.settings.mode == mode,
              !wasRunning || !orchestration.isPaused else { return .failed }
        return nil
    }
}

extension CockpitRootView {
    /// The notice of a declined delegation takes the ordinary way of the Cockpit's notices: queued
    /// for the requester as the Cockpit's input (a Claude tile's own socket, else the readiness-guarded
    /// queue with its header), never typed from here. An answer no longer current is dropped.
    static func queueDelegationDeclineNotice(
        _ notice: String, to requester: SessionID, stillCurrent: () -> Bool,
        links: CockpitWorkerLinks = .shared,
    ) -> Bool {
        guard stillCurrent() else { return false }
        links.queue(notice, for: requester, sender: .cockpit)
        return true
    }

    func deliverDelegationAnswer(
        id: String, text: String, actionID: UUID, stillCurrent: @escaping @MainActor () -> Bool,
        execution: CockpitCompanionExecution?,
    ) async -> Bool {
        guard stillCurrent(), execution?.isCurrent ?? true,
              var pending = CockpitWorkerLinks.shared.takeApproval(id) else { return false }
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let provider = ["deepseek", "codex", "claude"].first(where: { reply.contains($0) }) {
            pending.action.provider = provider
        } else if !["ja", "ok", "freigeben", "yes", "start"].contains(where: { reply.hasPrefix($0) }) {
            do {
                let notice = "[Cockpit] Der Nutzer hat die Delegation \(id) abgelehnt; "
                    + "erledige den Teil selbst oder frag nach." + Self.declineWords(text)
                try await execution?.requireForEffect()
                guard Self.queueDelegationDeclineNotice(notice, to: pending.requester, stillCurrent: stillCurrent)
                else { throw CancellationError() }
                settleDelegationReceipt(id, state: .declined, reason: "Vom Nutzer abgelehnt.")
                return true
            } catch {
                CockpitWorkerLinks.shared.addApproval(pending)
                CockpitQuestionDelivery.note(actionID, error.localizedDescription)
                return false
            }
        }
        do {
            guard stillCurrent() else { throw CancellationError() }
            try execution?.require()
            return try await startApprovedDelegation(
                pending, execution: execution, stillCurrent: stillCurrent,
            ) != nil
        } catch {
            if execution != nil {
                CockpitWorkerLinks.shared.addApproval(pending); return false
            }
            declineDelegation(id, requester: pending.requester, reason: error.localizedDescription)
            return true
        }
    }
}
