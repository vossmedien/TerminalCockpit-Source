import CockpitInboxFeature
import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import ReleaseChannelFeature

/// iPhone instructions that wait in a session's input queue, by command ID with their receipt
/// (`CockpitInstructionReceipts`). The phone shows "wartet auf freie Eingabe" until the Mac reports
/// "zugestellt" or "verworfen". Kept across restarts like the queue itself, for as long as a receipt.
@MainActor
enum CockpitCompanionQueuedInstructions {
    static let key = "cockpit.companion.queued-instructions"
    static let authorizationScope = "companion-instruction"
    static let workerScope = "companion-worker-handoff"
    static let directScope = "companion-direct-instruction"
    static var settling = Set<UUID>()
    /// A final word goes out before the receipt and the Mac's result record expire (both after a
    /// day): after that the phone would show "wartet" for good.
    static let reportedUntil = CockpitInstructionReceipts.lifetime - 60 * 60

    static func watch(_ commandID: UUID, receipt: UUID, defaults: UserDefaults = .cockpit, now: Date = Date()) {
        var all = load(defaults)
        // A duplicate observation cannot replace the durable receipt or restart its reporting window.
        guard all[commandID.uuidString] == nil else { return }
        all[commandID.uuidString] = Entry(receipt: receipt, since: now)
        save(all, defaults)
        CockpitForwardedDeviceGrants.shared.recordAdmission(commandID, now: now)
    }

    /// The message went on under a new receipt (a lead's provider handoff): its report follows it.
    static func follow(_ receipt: UUID, to next: UUID, defaults: UserDefaults = .cockpit) {
        var all = load(defaults)
        guard all.contains(where: { $0.value.receipt == receipt }) else { return }
        all = all.mapValues { $0.receipt == receipt ? Entry(receipt: next, since: $0.since) : $0 }
        save(all, defaults)
    }

    /// Command ID, receipt and start of every instruction still watched; ones older than a receipt go.
    static func watched(
        defaults: UserDefaults = .cockpit, now: Date = Date(),
    ) -> [(command: UUID, receipt: UUID, since: Date)] {
        let all = load(defaults)
        let current = all.filter { now.timeIntervalSince($0.value.since) < CockpitInstructionReceipts.lifetime }
        if current.count != all.count {
            save(current, defaults)
        }
        return current.compactMap { key, entry in UUID(uuidString: key).map { ($0, entry.receipt, entry.since) } }
    }

    static func forget(_ commandID: UUID, defaults: UserDefaults = .cockpit) {
        var all = load(defaults)
        guard all.removeValue(forKey: commandID.uuidString) != nil else { return }
        save(all, defaults)
    }

    private struct Entry: Codable {
        let receipt: UUID
        let since: Date
    }

    private static func load(_ defaults: UserDefaults) -> [String: Entry] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }

    private static func save(_ all: [String: Entry], _ defaults: UserDefaults) {
        if all.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: key)
        }
    }
}

extension CockpitRootView {
    static let instructionDropped = String(
        localized: "Die Session wurde geschlossen oder ihre Kachel entfernt, bevor ihre Eingabe frei war.",
        bundle: .main,
    )
    static let instructionStillWaiting = String(
        localized: """
        Die Nachricht wartet seit fast einem Tag auf freie Eingabe; ob sie noch eingegeben wird, meldet \
        der Mac nicht mehr. Bitte am Mac prüfen.
        """,
        bundle: .main,
    )
    static let instructionUnknown = String(
        localized: "Der Mac weiß nicht mehr, ob die Nachricht eingegeben wurde. Bitte am Mac prüfen.",
        bundle: .main,
    )
    static let instructionExpired = String(
        localized: """
        Die Nachricht ist abgelaufen, weil die Session innerhalb der Frist nicht gestartet wurde. \
        Sie wurde nicht eingegeben.
        """,
        bundle: .main,
    )

    /// On every companion tick: an instruction from the iPhone that waited in the input queue and
    /// was typed or dropped since gets its final result, so the phone's "wartet" turns into
    /// "zugestellt" or into the reason it was not. One that still waits after `reportedUntil` (a
    /// session whose process ended but whose tile stayed), or whose receipt is gone, is reported as
    /// unclear, without a retry: it may still be typed.
    func settleQueuedCompanionInstructions(now: Date = Date()) {
        configureCompanionInstructionAuthorization()
        let bridge = CockpitCompanion.shared.bridge
        for (commandID, receipt, since) in CockpitCompanionQueuedInstructions.watched(now: now) {
            if handlesCompanionProjectInstructionHandOver(commandID, receipt: receipt)
                || settleRefusedDeviceCopy(commandID, receipt: receipt) {
                continue
            }
            if settleFirstCompanionProjectInstruction(commandID, receipt: receipt)
                || settleBoundCompanionProjectInstruction(commandID, receipt: receipt) {
                continue
            }
            if let native = nativeInstructionReceipt(intentID: commandID.uuidString),
               native.receiptID == receipt,
               native.authorizationScope == CockpitCompanionQueuedInstructions.authorizationScope {
                guard CockpitCompanionQueuedInstructions.settling.insert(commandID).inserted else { continue }
                Task {
                    defer { CockpitCompanionQueuedInstructions.settling.remove(commandID) }
                    await orchestration?.settleQueuedUserInstruction(actionID: commandID, receipt: native)
                    guard nativeInstructionReceipt(intentID: commandID.uuidString) == native else { return }
                    settleCompanionInstruction(commandID, receipt: receipt, since: since, now: now)
                }
                continue
            }
            guard let report = Self.queuedInstructionReport(instructionState(receipt), since: since, now: now),
                  bridge.settleWaitingCommand(commandID, reason: report.reason, detail: report.detail)
            else { continue }
            CockpitCompanionQueuedInstructions.forget(commandID)
            CockpitCompanionExecutionRegistry.release(commandID.uuidString)
        }
    }

    private func settleCompanionInstruction(_ commandID: UUID, receipt: UUID, since: Date, now: Date) {
        guard let report = Self.queuedInstructionReport(instructionState(receipt), since: since, now: now),
              CockpitCompanion.shared.bridge.settleWaitingCommand(
                  commandID,
                  reason: report.reason,
                  detail: report.detail,
              )
        else { return }
        CockpitCompanionQueuedInstructions.forget(commandID)
        CockpitCompanionExecutionRegistry.release(commandID.uuidString)
    }

    /// Synchronous registry fence for non-typing paths; native typing additionally uses the async F/B fence.
    func requireCompanionInstructionExecution(_ receipt: NativeInstructionReceipt) throws {
        guard [
            CockpitCompanionQueuedInstructions.directScope,
            CockpitCompanionQueuedInstructions.authorizationScope,
            CockpitCompanionQueuedInstructions.workerScope,
        ]
        .contains(receipt.authorizationScope ?? "") else { return }
        guard CockpitCompanionExecutionRegistry.operation(for: receipt.intentID)?.allows(receipt) == true else {
            throw SessionInputNotWanted()
        }
    }

    /// Re-reads the live original F/B lease for a bound Companion instruction immediately before
    /// native input. A recovered journal record has no in-memory lease and is rejected.
    func requireBoundCompanionInstructionExecution(_ receipt: NativeInstructionReceipt) async throws {
        // Also the channel's last check: a copy at a new lead goes only while its device grant holds.
        if forwardedDeviceCopyReadiness(receipt) != nil {
            throw SessionInputNotWanted()
        }
        guard [
            CockpitCompanionQueuedInstructions.directScope,
            CockpitCompanionQueuedInstructions.authorizationScope,
            CockpitCompanionQueuedInstructions.workerScope,
        ].contains(receipt.authorizationScope ?? "") else { return }
        guard let execution = CockpitCompanionExecutionRegistry.operation(for: receipt.intentID),
              execution.allows(receipt) else { throw SessionInputNotWanted() }
        try await execution.requireForEffect()
        guard execution.allows(receipt) else { throw SessionInputNotWanted() }
    }

    func configureCompanionInstructionAuthorization() {
        CockpitForwardedDeviceGrants.shared.watchRevocations()
        configureNativeInstructionAuthorization(namespace: CockpitCompanionQueuedInstructions.directScope) { receipt in
            guard receipt.receiptID == UUID(uuidString: receipt.intentID),
                  receipt.authorizationID == receipt.intentID,
                  receipt.authorizationScope == CockpitCompanionQueuedInstructions.directScope,
                  let record = NativeInstructionJournal.shared.records[receipt.intentID], record.receipt == receipt,
                  Self.nativeInstructionPayloadDigest(
                      payloadIdentity: CockpitCompanionQueuedInstructions.directScope,
                      text: record.text,
                  ) == receipt.payloadDigest else {
                return .reject("Die Gerätefreigabe gilt nicht mehr; kein erneuter Versand.")
            }
            do { try await requireBoundCompanionInstructionExecution(receipt) }
            catch { return .reject("Die Gerätefreigabe gilt nicht mehr; kein erneuter Versand.") }
            return .ready
        }
        configureNativeInstructionAuthorization(namespace: CockpitCompanionQueuedInstructions.authorizationScope) {
            await companionInstructionAuthorization($0)
        }
    }

    private func companionInstructionAuthorization(_ receipt: NativeInstructionReceipt) async
        -> NativeInstructionReadiness {
        guard let execution = CockpitCompanionExecutionRegistry.operation(for: receipt.intentID),
              execution.allows(receipt)
        else { return .reject("Die Gerätefreigabe gilt nicht mehr; kein erneuter Versand.") }
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating else {
            return .wait("Das Hauptfenster wird noch wiederhergestellt.")
        }
        guard let commandID = UUID(uuidString: receipt.intentID), receipt.receiptID == commandID,
              receipt.authorizationID == receipt.intentID,
              receipt.authorizationScope == CockpitCompanionQueuedInstructions.authorizationScope,
              let controller = orchestration,
              let record = NativeInstructionJournal.shared.records[receipt.intentID], record.receipt == receipt,
              let decision = controller.state.journal.first(where: { $0.actionID == commandID }),
              decision.inReplyTo == commandID, decision.actionKind == .userReply,
              decision.deliveredInstruction == record.text,
              Self.nativeInstructionPayloadDigest(
                  payloadIdentity: CockpitCompanionQueuedInstructions.authorizationScope, text: record.text,
              ) == receipt.payloadDigest,
              let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
              let context = controller.currentContext(forSession: session.id), context.identity == decision.target,
              companionInstructionContextIsCurrent(session, context: context, controller: controller),
              receipt.target.accountID == session.accountID, receipt.target.projectID == session.projectID,
              receipt.target.threadID == session.threadID else {
            return .reject("Die Freigabe für diesen Eingriff gilt nicht mehr.")
        }
        return await companionInstructionReadiness(receipt, session: session, context: context, controller: controller)
    }

    private func companionInstructionReadiness(
        _ receipt: NativeInstructionReceipt, session: WorkspaceSession, context: OrchestrationSessionContext,
        controller: OrchestrationController,
    ) async -> NativeInstructionReadiness {
        guard !CockpitRunningSessionMemory.isOrchestrationPausedByUser, !controller.isPaused else {
            return .wait("Der Orchestrator ist pausiert.")
        }
        guard CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil else {
            return .wait("Die Accountreserve erlaubt aktuell keine neue Projektarbeit.")
        }
        do {
            guard let commands = sessionCommands, let thread = session.threadID else {
                return .wait("Der native Thread ist noch nicht verfügbar.")
            }
            guard let execution = CockpitCompanionExecutionRegistry.operation(for: receipt.intentID) else {
                return .reject("Die Gerätefreigabe fehlt; kein erneuter Versand.")
            }
            try await execution.requireForEffect()
            // Claude has no app-server thread to observe; its input is held until free where it is typed.
            if !session.isClaudeSession {
                let observation = try await commands.observeCLI(accountID: session.accountID, threadID: thread)
                try await execution.requireForEffect()
                let answering = observation.waiting?.pending?.status == .waitingOnUserInput
                guard (!observation.isWorking && observation.waiting?.pending == nil) || answering else {
                    return .wait(UserInstructionOutcome.waitingDetail)
                }
            }
            try await controller.authorizeQueuedUserInstruction(actionID: receipt.receiptID)
            guard execution.isCurrent, companionInstructionContextIsCurrent(
                session,
                context: context,
                controller: controller,
            ),
                !CockpitRunningSessionMemory.isOrchestrationPausedByUser,
                CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil,
                NativeInstructionJournal.shared.records[receipt.intentID]?.receipt == receipt else {
                return .reject("Die Freigabe für diesen Eingriff gilt nicht mehr.")
            }
            return .ready
        } catch OrchestrationError.permissionChanged {
            return .reject("Die Freigabe für diesen Eingriff gilt nicht mehr.")
        } catch {
            return .wait(error.localizedDescription)
        }
    }

    func companionInstructionContextIsCurrent(
        _ session: WorkspaceSession, context: OrchestrationSessionContext, controller: OrchestrationController,
    ) -> Bool {
        guard let current = workspaceSessions.first(where: { $0.id == session.id }),
              orchestration === controller, controller.currentContext(forSession: session.id) == context,
              context.usesTerminalInput, context.identity.sessionID == current.id,
              context.identity.accountID == current.accountID, context.identity.projectID == current.projectID,
              context.identity.threadID == current.threadID,
              Self.supervisedRuntimeIdentifier(current, codexCLI: codexCLIIdentifier(current.id))
              == context.identity.runtimeIdentifier,
              context.permissions == current.permissions,
              context.workingDirectory == URL(fileURLWithPath: current.path),
              context.model?.model == current.model, context.model?.reasoningEffort == current.reasoning,
              runtimeStore.runtime(for: current.id)?.lifecycle.isRunning == true else { return false }
        return true
    }
}
