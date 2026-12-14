import CompanionAPI
import CryptoKit
import Foundation

@MainActor
public extension CompanionBridge {
    internal func consumeCommands(
        _ items: [CompanionEnvelope], level: CompanionAccessLevel, now: Date,
        execute: @escaping CompanionCommandExecutor,
    ) throws -> [String] {
        guard ledger.isHealthy else { throw CompanionCommandLedgerFailure.unavailable }
        var removeLegacyOrConflicting: [String] = []
        for envelope in items where envelope.kind == .command {
            guard let command = try? envelope.decode(CompanionCommand.self),
                  envelope.id == command.commandID.uuidString else { continue }
            let authentication: CompanionPayloadAuthentication?
            do {
                authentication = try verifiedCommandAuthentication(envelope)
                try protection?.validate(authentication, expiresAt: command.expiresAt)
            } catch { removeLegacyOrConflicting.append(envelope.recordName); continue }
            switch ledger.begin(command, now: now, authentication: authentication) {
            case .legacy, .conflicting:
                removeLegacyOrConflicting.append(envelope.recordName)
            case .existing:
                break
            case .unavailable:
                throw CompanionCommandLedgerFailure.unavailable
            case .started:
                // The receipt's read time is the Mac's own, after the fetch (TC#59).
                phoneLink.noteRead(command, at: Date())
                if let reason = CompanionCommandValidator.rejection(
                    for: command, level: level, alreadyProcessed: false, now: now,
                ) {
                    ledger.finish(.init(
                        commandID: command.commandID, outcome: .rejected,
                        reason: reason, handledAt: Date(), targetBinding: command.targetBinding,
                        projectRequest: command.projectRequest,
                    ))
                    handledCommands += 1
                } else {
                    protection?.bind(authentication, kind: .command, expiresAt: command.expiresAt)
                    startCommandJob(command, execute: execute)
                }
            }
        }
        return removeLegacyOrConflicting
    }

    private func verifiedCommandAuthentication(_ envelope: CompanionEnvelope) throws
        -> CompanionPayloadAuthentication? {
        switch envelope.origin {
        case .locallyEncoded: return nil
        case .legacyRecord: throw CompanionEnvelopeFailure.invalidIdentity
        case let .authenticated(authentication):
            guard authentication.requestID == UUID(uuidString: envelope.id),
                  authentication.payloadDigest == Data(SHA256.hash(data: envelope.payload)) else {
                throw CompanionEnvelopeFailure.invalidIdentity
            }
            return authentication
        }
    }

    private func startCommandJob(_ command: CompanionCommand, execute: @escaping CompanionCommandExecutor) {
        let generation = connectionGeneration, readAt = Date()
        commandJobs[command.commandID] = Task { [weak self] in
            guard let self, generation == connectionGeneration, !isDisconnecting else { return }
            defer { logCommandTiming(command, readAt: readAt) }
            let reason: CompanionCommandResult.Reason?
            do {
                if let protection {
                    guard let permit = protection.permit(kind: .command, id: command.commandID) else {
                        throw CompanionEnvelopeFailure.invalidIdentity
                    }
                    try permit.validate()
                }
                reason = await execute(command)
            } catch { reason = .notPermitted }
            // Taken before any early return, so a dropped connection leaves no detail behind.
            let detail = commandDetails.removeValue(forKey: command.commandID)
            let receipt = commandReceipts.removeValue(forKey: command.commandID)
            let waits = waitingCommands.remove(command.commandID) != nil
            guard generation == connectionGeneration, !isDisconnecting else { return }
            ledger.finish(.init(
                commandID: command.commandID,
                outcome: reason == nil ? .executed : .rejected,
                reason: reason, handledAt: Date(), detail: detail,
                waitsForFreeInput: waits && reason == .alreadyProcessed ? true : nil,
                receipt: receipt, targetBinding: command.targetBinding, projectRequest: command.projectRequest,
            ))
            handledCommands += 1
            commandJobs[command.commandID] = nil
            protection?.release(kind: .command, id: command.commandID)
            scheduleCommandFlush()
        }
    }

    /// A production executor must retain this exact permit through every awaited/queued effect.
    func executionPermit(kind: CompanionItemKind, id: UUID) -> CompanionExecutionPermit? {
        protection?.permit(kind: kind, id: id)
    }

    /// Global chats a restart closed unanswered, oldest first. Their words are not restored: the
    /// permit stays transient, so only the phone can send them again.
    func interruptedChats() -> [(id: UUID, status: String)] {
        guard ledger.isHealthy else { return [] }
        return ledger.interruptedChats()
    }

    /// Before a chat's first action, so a restart cannot offer to repeat what may have run.
    func noteActionsStarted(of commandID: UUID) {
        ledger.noteActionsStarted(of: commandID)
    }

    func noteInterruption(of commandID: UUID) {
        ledger.noteInterruption(of: commandID)
    }

    /// The authenticated original command's target, for attributing its later native reply.
    func originalTargetBinding(of commandID: UUID) -> CompanionSessionBinding? {
        guard ledger.isHealthy else { return nil }
        return ledger.targetBinding(of: commandID)
    }

    /// The admitted first project request, retained after its wire command and watcher are removed.
    func originalProjectRequest(of commandID: UUID) -> CompanionProjectChatRequest? {
        guard ledger.isHealthy else { return nil }
        return ledger.projectRequest(of: commandID)
    }

    /// First-request replies retain the binding already taught to the phone, including after restart.
    func originalProjectReceipt(of commandID: UUID) -> CompanionCommandReceipt? {
        guard ledger.isHealthy, let request = ledger.projectRequest(of: commandID),
              let receipt = ledger.receipt(of: commandID), receipt.projectRequest == request else { return nil }
        return receipt
    }

    /// Original bound proof only; reading neither reconciles nor grants a dispatch.
    func originalBoundReceipt(of commandID: UUID, binding: CompanionSessionBinding) -> CompanionCommandReceipt? {
        guard ledger.isHealthy, binding.isValid, ledger.projectRequest(of: commandID) == nil,
              ledger.targetBinding(of: commandID) == binding, let receipt = ledger.receipt(of: commandID),
              receipt.commandID == commandID, receipt.binding == binding, receipt.projectRequest == nil
        else { return nil }
        return receipt
    }

    /// Revalidates an original waiting ledger claim without consuming or dispatching its command.
    /// The host must first match its durable authorization to the exact waiting native receipt,
    /// payload and target. Submitted/unknown receipts only reconcile; they never use this entry.
    func waitingExecutionPermit(
        commandID: UUID, authentication: CompanionPayloadAuthentication,
    ) -> CompanionExecutionPermit? {
        guard !isDisconnecting, commandJobs[commandID] == nil, let protection,
              let command = ledger.waitingCommand(commandID, authentication: authentication),
              command.commandID == commandID else { return nil }
        do {
            try protection.validate(authentication, expiresAt: command.expiresAt)
        } catch { return nil }
        protection.bind(authentication, kind: .command, expiresAt: command.expiresAt)
        defer { protection.release(kind: .command, id: commandID) }
        return protection.permit(kind: .command, id: commandID)
    }

    /// The executor's own words for why `commandID` failed; the phone shows them with the result.
    /// `waitsForFreeInput`: it is not typed yet but waits in the session's input queue, and
    /// `settleWaitingCommand` reports later whether it went in.
    func explainCommand(_ commandID: UUID, _ detail: String, waitsForFreeInput: Bool = false) {
        guard commandJobs[commandID] != nil else { return }
        commandDetails[commandID] = detail
        if waitsForFreeInput {
            waitingCommands.insert(commandID)
        }
    }

    /// Actual host journal proof only; calling this neither executes nor grants an operation.
    func recordReceipt(_ receipt: CompanionCommandReceipt, for command: CompanionCommand) {
        guard commandJobs[command.commandID] != nil, receipt.matches(command) else { return }
        commandReceipts[command.commandID] = receipt
    }

    /// The final result of a command that waited for a free input: `reason` nil when it was typed.
    /// Published again under the same command ID; the iPhone replaces "wartet" with it. Returns false
    /// while the command's first result is not in yet (ask again later), true when there is nothing
    /// (more) to report.
    func settleWaitingCommand(
        _ commandID: UUID, reason: CompanionCommandResult.Reason?, detail: String? = nil,
        receipt: CompanionCommandReceipt? = nil, waitsForFreeInput: Bool? = nil,
    ) -> Bool {
        guard !isDisconnecting else { return false }
        // The read slot settles every second while the phone is in front (TC#59): the same report again
        // would only rewrite its time and republish an unchanged result.
        let settled = CompanionPhoneLink.Settled(
            reason: reason, detail: detail, receipt: receipt, waitsForFreeInput: waitsForFreeInput,
        )
        guard phoneLink.settled[commandID] != settled else { return true }
        let result = CompanionCommandResult(
            commandID: commandID, outcome: reason == nil ? .executed : .rejected, reason: reason,
            handledAt: Date(), detail: detail, waitsForFreeInput: waitsForFreeInput, receipt: receipt,
            targetBinding: ledger.targetBinding(of: commandID),
            projectRequest: ledger.projectRequest(of: commandID),
        )
        switch ledger.revise(result) {
        case .notFinished:
            return false
        case .revised:
            phoneLink.settled[commandID] = settled
            scheduleCommandFlush()
            return true
        case .final:
            return true
        }
    }

    internal func scheduleCommandFlush() {
        guard !isDisconnecting else { return }
        commandFlushRequested = true
        guard commandFlushJob == nil else { return }
        let generation = connectionGeneration
        commandFlushJob = Task { [weak self] in
            await self?.runCommandFlush(generation: generation)
        }
    }

    private func runCommandFlush(generation: UUID) async {
        while commandFlushRequested, generation == connectionGeneration, !isDisconnecting {
            commandFlushRequested = false
            do {
                try await drainCommandResults(generation: generation)
            } catch {
                if generation == connectionGeneration {
                    recordCommandFlushError(error)
                }
                break
            }
        }
        commandFlushJob = nil
        if commandFlushRequested, generation == connectionGeneration, !isDisconnecting {
            scheduleCommandFlush()
        }
    }

    /// Receipts (`CompanionReceipts`) go first: "gelesen" before the result, "übergeben" with it.
    /// A refused receipt waits for the next flush, so it costs at most one write per flush.
    private func drainCommandResults(generation: UUID) async throws {
        var receiptsRefused = false
        while generation == connectionGeneration, !isDisconnecting {
            let pending = ledger.nextPending(excluding: Set(commandJobs.keys))
            if case let .publish(result) = pending {
                phoneLink.noteResult(result, at: Date())
            }
            if !receiptsRefused {
                receiptsRefused = await !flushPhoneLink(generation: generation)
            }
            guard let pending else { break }
            switch pending {
            case let .publish(result):
                try await publishCommandResultWithFile(result)
                guard generation == connectionGeneration, !isDisconnecting else { return }
                ledger.markPublished(result)
                wakePhone(after: result)
            case let .removeRequest(id):
                try await transport.delete(
                    recordNames: ["\(CompanionItemKind.command.rawValue).\(id.uuidString)"], in: .phone,
                )
                guard generation == connectionGeneration, !isDisconnecting else { return }
                ledger.markRequestRemoved(id)
            }
        }
        let now = Date()
        let expired = ledger.expiredResultNames(now: now)
        if !expired.isEmpty, generation == connectionGeneration, !isDisconnecting {
            await removeExpiredReceipts(expired)
            try await transport.delete(recordNames: expired, in: .state)
            guard generation == connectionGeneration, !isDisconnecting else { return }
            ledger.forgetExpired(now: now)
        }
    }
}

private enum CompanionCommandLedgerFailure: LocalizedError {
    case unavailable

    var errorDescription: String? {
        String(
            localized: "Der Companion-Zustellverlauf ist nicht lesbar. Befehle wurden nicht ausgeführt.",
            bundle: .main,
        )
    }
}
