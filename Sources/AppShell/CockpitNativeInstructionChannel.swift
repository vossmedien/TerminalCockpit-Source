import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// What became of a journal input offered to a Claude tile's own socket.
enum NativeChannelOutcome: Equatable {
    /// Settled: accepted into Claude's queue, held there, rejected, or unprovable.
    case settled
    /// Still waiting (authority, stop or the tile's typing lock); tried again next round.
    case deferred
    /// No socket, or its inbox refused it: the record stays waiting for the typed lane.
    case typed
}

/// Journal inputs reach a Claude tile over its own socket as Claude Code's peer message (ADR 0027):
/// a worker's report, the orchestrator's or the Cockpit's message and another session's note under
/// their own names, the user's own text under the tile's user channel name. They land in its native
/// queue at once, busy or idle, beside an open dialog or a draft, and its transcript proves the receipt.
/// Typed, they waited for a free composer, and one unrecognised own paste held the vsmBooking lead's
/// report for good (24.10.2026). So does a worker's first brief (`NativeBriefChannel`, TC#211); other
/// launches and goal requests stay typed (`takesNativeChannelAtAnySize`). Longer texts go as a file
/// (`ClaudePeerEnvelope.oversized`); anything typed is a marked, noted fallback (`ClaudeTypedFallback`).
extension CockpitRootView {
    static func takesNativeChannel(_ record: NativeInstructionRecord) -> Bool {
        takesNativeChannelAtAnySize(record)
    }

    /// A peer input waits, untouched in the journal, while the tile shows Claude's usage-limit menu or
    /// the CLI reports a limit: typed in, it opened the menu (21.11.2026). Once the reset and "Wait
    /// here" free the tile it goes the usual way, once. A runtime handover waits for the menu only; a
    /// model's own limit is what it switches away from (`requireRuntimeSwitchOutsideAccountLimit`).
    static func waitsForLimit(_ record: NativeInstructionRecord, screen: String, limited: Bool) -> Bool {
        guard takesNativeChannel(record) else { return false }
        return record.receipt.authorizationScope == "runtime-switch"
            ? ClaudeUsageLimitMenu.isShown(on: screen)
            : refusesLimitedDelivery(screen: screen, limited: limited)
    }

    /// Whether a peer input to this tile goes over its own socket rather than being typed.
    func reachesOverOwnChannel(_ session: WorkspaceSession) -> Bool {
        guard session.isClaudeSession, let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              lifecycle.isRunning, let pid = lifecycle.processIdentifier,
              !CockpitRefusingInboxes.processes.contains(CockpitRefusingInboxes.key(pid)) else { return false }
        let tile = claudePeerTile(session, pid: pid)
        return (try? ClaudePeerMessenger.socket(pid: pid, configurationDirectory: tile.configurationDirectory)) != nil
    }

    func deliverNativeInstructionOverOwnChannel(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
    ) async throws -> NativeChannelOutcome {
        if session.isClaudeSession, Self.waitsForLimit(
            record, screen: runtimeStore.runtime(for: session.id)?.lifecycle.liveScreenText ?? "",
            limited: ClaudeActivityMonitor.shared.limited.contains(session.id),
        ) {
            return .deferred
        }
        let brief = NativeBriefChannel.rides(record) && session.isClaudeSession
        guard Self.takesNativeChannel(record), session.isClaudeSession,
              let name = SessionInputSender(rawValue: record.senderIdentifier)?.peerName,
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning,
              let pid = lifecycle.processIdentifier
        else { return .typed }
        let tile = claudePeerTile(session, pid: pid)
        let refused = CockpitRefusingInboxes.processes.contains(CockpitRefusingInboxes.key(pid))
        let socket = !refused
            && (try? ClaudePeerMessenger.socket(pid: pid, configurationDirectory: tile.configurationDirectory)) != nil
        let reason: ClaudeTypedFallback.Reason = refused ? .refusingInbox : socket ? .notReady : .noSocket
        guard brief else {
            if socket {
                return try await sendOverOwnChannel(record, as: name, tile: tile, session: session)
            }
            await noteTypedFallback(record.receipt.intentID, reason: reason)
            return .typed
        }
        let outcome = try await deliverBriefOverOwnChannel(
            record, as: name, tile: tile, session: session, socket: socket, refused: refused,
        )
        if outcome == .typed {
            await noteTypedBriefFallback(record.receipt.intentID, reason: reason)
        }
        return outcome
    }

    /// The user's own text under the tile's user channel name (`ClaudeUserChannel`). `.typed` only for a
    /// text or a tile without that channel, or when nothing was written: after a first byte it is
    /// never typed as well.
    func deliverNativeUserInstructionOverOwnChannel(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
    ) async throws -> NativeChannelOutcome {
        guard Self.takesUserChannel(record), let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              lifecycle.isRunning, let pid = lifecycle.processIdentifier else { return .typed }
        guard let name = userChannelName(session, pid: pid) else {
            await noteTypedFallback(record.receipt.intentID, reason: userChannelFallbackReason(session, pid: pid))
            return .typed
        }
        return try await sendOverOwnChannel(record, as: name, tile: claudePeerTile(session, pid: pid), session: session)
    }

    func sendOverOwnChannel(
        _ record: NativeInstructionRecord, as name: String, tile: ClaudePeerTile, session: WorkspaceSession,
    ) async throws -> NativeChannelOutcome {
        let pid = tile.pid
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit() else { return .deferred }
        let authority = NativeChannelAuthority(session)
        // What the channel may not send, the typed lane checks again and settles in the journal; the
        // input loses its place ahead of the queue, so a lasting wait never holds the user's text.
        guard await nativeChannelAuthorized(record.receipt.intentID, authority: authority)
        else { return NativeChannelDeclines.decline(record.receipt.intentID, session: session.id) }
        let sent: ClaudeCockpitRelay.Sent
        do {
            sent = try await CockpitTypingLock.run(session.id, until: Date().addingTimeInterval(30)) {
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                guard await nativeChannelAuthorized(record.receipt.intentID, authority: authority) else {
                    throw NativeChannelDeclined()
                }
                try await NativeInstructionJournal.shared.transition(
                    record.receipt.intentID, to: .sending, observedThreadID: session.threadID,
                )
                return try await Task.detached(priority: .userInitiated) {
                    try await MainActor.run { try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit) }
                    return try ClaudeCockpitRelay.send(record.text, as: name, to: tile)
                }.value
            }
        } catch is CockpitTypingBusy {
            return .deferred
        } catch is NativeChannelDeclined {
            return NativeChannelDeclines.decline(record.receipt.intentID, session: session.id)
        } catch {
            return try await unsentNativeChannel(record.receipt.intentID, error: error, pid: pid)
        }
        let timeout = NativeBriefChannel.rides(record) ? NativeBriefChannel.confirmation : .seconds(20)
        let delivery = await Task.detached(priority: .utility) {
            await ClaudeCockpitRelay.awaitDelivery(sent, to: tile, timeout: timeout)
        }.value
        return try await settleNativeChannel(record, delivery: delivery, sent: sent, session: session, pid: pid)
    }

    /// Nothing left before a failed connect or a stop: the record waits again, a refusing socket
    /// goes to the typed lane for good (otherwise every round tried it anew). A failed write may
    /// have left part of the text, so it is not sent a second time.
    func unsentNativeChannel(_ intentID: String, error: Error, pid: Int32) async throws -> NativeChannelOutcome {
        let journal = NativeInstructionJournal.shared
        guard let current = journal.records[intentID]?.receipt, current.phase == .sending else {
            if error is CockpitGlobalStopPolicyError {
                return .deferred
            }
            throw error
        }
        if error as? ClaudePeerUnavailable == .writeFailed {
            try await journal.transition(
                intentID, to: .unknown, detail: "Schreiben in den Kanal der Session brach ab; kein erneuter Versand.",
            )
            await noteUnconfirmedUserInput(intentID, target: current.target.sessionID, pid: pid)
            return .settled
        }
        if error is CockpitGlobalStopPolicyError {
            try await journal.returnUnsent(
                intentID, expected: current, redelivery: false, detail: "Gestoppt vor dem Versand; nichts gesendet.",
            )
            return .deferred
        }
        noteClosedChannel(error, pid: pid)
        let reason = ClaudeTypedFallback.Reason(error)
        try await journal.returnUnsent(
            intentID, expected: current, redelivery: false, detail: ClaudeTypedFallback.receipt(reason),
        )
        await noteTypedFallback(intentID, reason: reason)
        return .typed
    }

    func settleNativeChannel(
        _ record: NativeInstructionRecord, delivery: ClaudePeerDelivery, sent: ClaudeCockpitRelay.Sent,
        session: WorkspaceSession, pid: Int32,
    ) async throws -> NativeChannelOutcome {
        let journal = NativeInstructionJournal.shared
        let intentID = record.receipt.intentID
        let outcome = String(describing: delivery)
        CockpitOrchestrationLog.logger.notice(
            "native input \(intentID, privacy: .public) over its socket: \(outcome, privacy: .public)",
        )
        switch delivery {
        case .delivered:
            try await journal.transition(
                intentID, to: .accepted, detail: "Über den eigenen Kanal in Claudes Warteschlange angenommen.",
                observedThreadID: session.threadID,
                nativeTurnID: ClaudePeerTranscript.turnID(messageID: sent.envelope.messageID),
            )
            await observeNativeGoalInstruction(intentID)
            if record.senderIdentifier == SessionInputSender.orchestrator.rawValue {
                await noteRelay(.delivered, sender: .orchestrator, session: session)
            }
        case .held:
            try await journal.transition(
                intentID, to: .submitted, detail: NativeInstructionReceipt.heldPeerDetail,
            )
            if record.senderIdentifier == SessionInputSender.user.rawValue {
                await noteRelay(.held, sender: .user, session: session)
            }
        case .pending:
            try await journal.transition(
                intentID, to: .unknown,
                detail: "Über den eigenen Kanal gesendet; Empfang ohne lesbares Transkript nicht belegt.",
            )
            await noteUnconfirmedUserInput(intentID, target: session.id, pid: pid)
        case .notDelivered:
            return try await undeliveredOverChannel(record, session: session, pid: pid)
        }
        return .settled
    }

    /// The user's own text may have left and nothing proves it arrived: the chat says so, and later texts
    /// of this process are typed.
    private func noteUnconfirmedUserInput(_ intentID: String, target: SessionID, pid: Int32) async {
        guard NativeInstructionJournal.shared.records[intentID]?.senderIdentifier
            == SessionInputSender.user.rawValue else { return }
        CockpitUserChannel.typedProcesses.insert(CockpitRefusingInboxes.key(pid))
        guard let session = windowRegistry.hotSession(for: target) else { return }
        await noteRelay(.unconfirmed, sender: .user, session: session)
    }

    /// A readable transcript without the message: the inbox refused it, so later texts are typed. This one
    /// is typed only if it is no user's: a late record would make a copy a second turn of the user's words.
    private func undeliveredOverChannel(
        _ record: NativeInstructionRecord, session: WorkspaceSession, pid: Int32,
    ) async throws -> NativeChannelOutcome {
        let journal = NativeInstructionJournal.shared
        let intentID = record.receipt.intentID
        CockpitRefusingInboxes.processes.insert(CockpitRefusingInboxes.key(pid))
        if record.senderIdentifier == SessionInputSender.user.rawValue {
            try await journal.transition(
                intentID, to: .unknown, detail: "Über den Kanal gesendet, in der Kachel nicht bestätigt; "
                    + "sie wird nicht zusätzlich eingegeben. Bitte in der Session nachsehen.",
            )
            await noteRelay(.unconfirmed, sender: .user, session: session)
            return .settled
        }
        guard let current = journal.records[intentID]?.receipt else { return .settled }
        try await journal.returnUnsent(
            intentID, expected: current, redelivery: false, detail: ClaudeTypedFallback.receipt(.refusingInbox),
        )
        await noteTypedFallback(intentID, reason: .refusingInbox)
        return .typed
    }

    /// The same authority the typed lane renews before every byte: the scope's grant, the exact
    /// native target, and each origin's own execution fence. False sends nothing; a grant that
    /// waits or refuses is recorded as in the typed lane.
    private func nativeChannelAuthorized(_ intentID: String, authority: NativeChannelAuthority) async -> Bool {
        let journal = NativeInstructionJournal.shared
        guard let receipt = journal.records[intentID]?.receipt, receipt.phase == .waiting,
              let current = windowRegistry.hotSession(for: receipt.target.sessionID),
              authority.matches(current) else { return false }
        if receipt.authorizationID != nil {
            guard let scope = receipt.authorizationScope,
                  let check = journal.authorizations[scope] else { return false }
            switch await check(receipt) {
            case .ready: break
            case let .wait(reason):
                if receipt.detail != reason {
                    _ = try? await journal.transition(intentID, to: .waiting, detail: reason, expectedReceipt: receipt)
                }
                return false
            case let .reject(reason):
                _ = try? await journal.transition(intentID, to: .rejected, detail: reason, expectedReceipt: receipt)
                return false
            }
        }
        guard await Self.matchesNativeTarget(receipt, actual: nativeInstructionTarget(current)),
              journal.records[intentID]?.receipt == receipt else { return false }
        do {
            try await requireBoundCompanionInstructionExecution(receipt)
            try CockpitAutonomousWorkerAuthority.require(receipt)
            try requireProjectLeadInstructionExecution(receipt)
            try requireScheduledOrchestratorInstructionExecution(receipt)
            try requireWorkerReportExecution(receipt)
            if receipt.authorizationScope == "external-note" {
                try requireExternalNoteAllowed(current)
            }
        } catch {
            return false
        }
        return true
    }

    /// A running Claude tile with a session socket whose inbox has not refused: its channel inputs
    /// go first. Without the socket they would be typed, ahead of the user's earlier text.
    func nativeChannelOpen(_ session: WorkspaceSession) -> Bool {
        guard session.isClaudeSession, let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              lifecycle.isRunning, let pid = lifecycle.processIdentifier,
              !CockpitRefusingInboxes.processes.contains(CockpitRefusingInboxes.key(pid)) else { return false }
        let directory = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        return (try? ClaudePeerMessenger.socket(pid: pid, configurationDirectory: directory)) != nil
    }
}

/// A check before the first byte declined; the typed lane decides and records why.
private struct NativeChannelDeclined: Error {}
