import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import SessionInsightFeature

extension CockpitRootView {
    /// The existing journal owns paste, crash recovery and native acceptance.
    func runExternalSessionNote(_ receipt: OrchestratorMessageReceipt, store: OrchestratorMessageInbox) async {
        let parkPermit = CockpitGlobalStopPolicy.shared.workPermit()
        configureNativeInstructionAuthorization(namespace: "external-note") { native in
            await externalNoteAuthorization(native, store: store)
        }
        var current = receipt
        do {
            let note = try ExternalSessionNote.decode(receipt.request), intent = "external-note:" + receipt.request.id
            if receipt.phase != .queued {
                try await reconcileExternalNote(receipt, note: note, intent: intent, store: store)
                return
            }
            let target = try externalNoteTarget(note, receipt: receipt)
            let authority = try await validateAndWakeNoteTarget(target, note: note, receipt: receipt)
            try await prepareAutoParkDelivery(receipt, target: target, identity: authority, permit: parkPermit)
            try requireExternalNoteAllowed(target)
            try await prepareOwnerHandbackResume(receipt, note: note, target: target, authority: authority)
            try requireExternalNoteAllowed(target)
            let claimed = try await Task.detached(priority: .utility) {
                try store.transition(
                    id: receipt.request.id, expected: .queued, to: .sending,
                    targetAccountID: target.accountID.rawValue.uuidString.lowercased(),
                    targetThreadID: note.targetThreadID,
                )
            }.value
            current = claimed
            let native = await enqueueNativeInstruction(
                intentID: intent, payloadIdentity: Self.externalNoteIdentity(
                    receipt.request, target: target, authority: authority,
                ),
                text: Self.externalNoteText(note, request: receipt.request, target: target), into: target,
                authorizationID: receipt.request.id, authorizationScope: "external-note", sender: .peer,
            )
            await projectExternalNote(claimed, native: native, store: store)
        } catch {
            await handleExternalNoteAdmission(error, current: current, store: store)
        }
    }

    private func handleExternalNoteAdmission(
        _ error: Error, current: OrchestratorMessageReceipt, store: OrchestratorMessageInbox,
    ) async {
        // Only preclaim holds can remain queued. Claimed/uncertain delivery is never replayed.
        guard current.phase == .queued else { return }
        switch CockpitExternalNoteAdmission.classify(error) {
        case let .waiting(reason): await recordExternalNoteWait(current, reason: reason, store: store)
        case let .rejected(reason):
            if let failed = await finishExternalNote(current, phase: .failed, error: reason, store: store) {
                Self.recordExternalNoteFailure(failed, reason: reason, sessions: workspaceSessions)
            }
        }
    }

    func externalNoteTarget(
        _ note: ExternalSessionNote, receipt: OrchestratorMessageReceipt,
    ) throws -> WorkspaceSession {
        guard !Self.externalNoteDeliveryExpired(note, acceptedAt: receipt.acceptedAt) else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_DELIVERY_EXPIRED")
        }
        let target = try CockpitExternalNoteAdmission.target(
            note, caller: receipt.request.caller,
            handedOffAccount: note.delegationID == nil ? nil : handedOffWorkerAccount(of: receipt.request.caller),
            sessions: workspaceSessions,
        )
        try requireCurrentExternalNoteLead(note, target: target)
        if hasAutoParkCandidate(note, receipt: receipt, target: target) {
            return target
        }
        let sleeping = CockpitResourceComposition.shared.wakesForInput(target.id)
        // The pre-claim check in `runExternalSessionNote` still runs on the switched account.
        try requireExternalNoteAllowed(target, wakeSwitchesAccount: sleeping && sleepWakeNeedsAccountSwitch(target))
        // A sleeping target is woken only after the note's authority is validated (`validateAndWakeNoteTarget`).
        guard runtimeStore.runtime(for: target.id)?.lifecycle.isRunning == true || sleeping else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_TARGET_NOT_RUNNING")
        }
        return target
    }

    /// Wake first, deliver after, and only for a note whose source and delegation authority held:
    /// the note is re-polled and delivered once the original runs again.
    private func validateAndWakeNoteTarget(
        _ target: WorkspaceSession, note: ExternalSessionNote, receipt: OrchestratorMessageReceipt,
    ) async throws -> String? {
        let authority = try await validateExternalNote(note, request: receipt.request, target: target)
        guard runtimeStore.runtime(for: target.id)?.lifecycle.isRunning != true,
              !hasAutoParkCandidate(note, receipt: receipt, target: target) else { return authority }
        throw CockpitExternalNoteAdmission.waiting(
            wakeSleepingTargetForDelivery(target.id) ? "NOTE_TARGET_WAKING" : "NOTE_TARGET_NOT_RUNNING",
        )
    }

    func validateExternalNote(
        _ note: ExternalSessionNote, request: OrchestratorMessageRequest, target: WorkspaceSession,
    ) async throws -> String? {
        let entries = sessionInsightEntries()
        let authority = try await sessionNoteAuthority(note, caller: request.caller, target: target)
        let delegation = authority.flatMap { authority in
            entries.first { $0.id.lowercased() == request.caller.sessionID }.flatMap { source in
                entries.first { $0.id.lowercased() == note.targetSessionID }.map {
                    SessionNoteDelegationBinding(delegationID: authority.delegationID, source: source, target: $0)
                }
            }
        }
        _ = try await Task.detached(priority: .utility) {
            try note.target(
                caller: request.caller, entries: entries, delegation: delegation,
                externalDelegation: request.caller.isManaged
                    ? nil : note.delegationID.flatMap { DelegationInbox.standard.externalReceipt(id: $0) },
            )
        }.value
        guard externalNoteSession(note, caller: request.caller).map({
            SessionGoalBinding(target).matches($0) && $0.effectiveHistoryAccountID == target
                .effectiveHistoryAccountID
        }) == true,
            try await sessionNoteAuthority(note, caller: request.caller, target: target) == authority
        else { throw CockpitExternalNoteAdmission.rejected("NOTE_TARGET_REBOUND_DURING_VALIDATION") }
        return try authority?.identity() ?? note.targetLeadBindingID
    }

    private func reconcileExternalNote(
        _ receipt: OrchestratorMessageReceipt, note: ExternalSessionNote, intent: String,
        store: OrchestratorMessageInbox,
    ) async throws {
        guard let record = try await NativeInstructionJournal.shared.lookup(intent) else {
            if receipt.phase == .sending {
                _ = await finishExternalNote(
                    receipt, phase: .unknown, error: "NATIVE_ADMISSION_UNCONFIRMED", store: store,
                )
            }
            return
        }
        if record.receipt.phase == .waiting,
           Self.externalNoteDeliveryExpired(note, acceptedAt: receipt.acceptedAt) {
            let expired = try await NativeInstructionJournal.shared.transition(
                intent, to: .rejected, detail: "NOTE_DELIVERY_EXPIRED",
            )
            await projectExternalNote(receipt, native: expired, store: store)
            return
        }
        await projectExternalNote(receipt, native: record.receipt, store: store)
    }

    func externalNoteSession(_ note: ExternalSessionNote, caller: OrchestratorMessageCaller) -> WorkspaceSession? {
        // A delegation's worker stays on the account its parent tile left in a recorded handoff.
        let handedOff = note.delegationID == nil ? nil : handedOffWorkerAccount(of: caller)
        guard let target = try? CockpitExternalNoteAdmission.target(
            note, caller: caller, handedOffAccount: handedOff, sessions: workspaceSessions,
        ) else { return nil }
        do { try requireCurrentExternalNoteLead(note, target: target) }
        catch { return nil }
        return target
    }

    /// The Codex account a managed caller's own tile left for Claude, proven by its provider origin.
    func handedOffWorkerAccount(of caller: OrchestratorMessageCaller) -> String? {
        guard caller.isManaged, let source = workspaceSessions.first(where: {
            $0.id.rawValue.uuidString.lowercased() == caller.sessionID
                && $0.accountID.rawValue.uuidString.lowercased() == caller.accountID && $0.isClaudeSession
        }) else { return nil }
        return CockpitProviderOrigins.origin(for: source.id)?.accountID.rawValue.uuidString.lowercased()
    }

    func requireExternalNoteAllowed(
        _ target: WorkspaceSession, allowManagedChat: Bool = false, wakeSwitchesAccount: Bool = false,
    ) throws {
        guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_CONSUMER_NOT_READY")
        }
        guard !CockpitManualGoalPauses.holds(target),
              CockpitClaudeGoalWaits.wait(for: target.id)?.isManual != true else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_TARGET_MANUALLY_PAUSED")
        }
        guard allowManagedChat || !isChatSession(target.id) else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_TARGET_IS_CHAT")
        }
        do {
            _ = try CockpitScopeStopLatch.shared.requireWorkAllowed(session: target.id, project: target.projectID)
        } catch { throw CockpitExternalNoteAdmission.rejected("NOTE_TARGET_STOPPED") }
        // A wake that switches off the exhausted account is not held by that account's reserve.
        if !wakeSwitchesAccount, CockpitAccountWorkReserve.shared.blocked[target.accountID] != nil {
            throw CockpitExternalNoteAdmission.waiting("NOTE_ACCOUNT_RESERVE_HELD")
        }
        _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        if questionCenter.blocksNoteInput(to: target.id, ownChannel: reachesOverOwnChannel(target)) {
            throw CockpitExternalNoteAdmission.waiting("NOTE_WAITING_FOR_USER")
        }
    }

    static func externalNoteIdentity(
        _ request: OrchestratorMessageRequest, target: WorkspaceSession, authority: String? = nil,
    ) -> String {
        // Path and history changes fence the same native session even without a process restart.
        var fields = [
            request.id, request.caller.accountID, request.caller.sessionID, request.caller.threadID, request.caller.cwd,
            target.path, target.effectiveHistoryAccountID.rawValue.uuidString,
        ]
        if let authority {
            fields.append(authority)
        }
        return fields.map { "\($0.utf8.count):" + $0 }.joined()
    }

    static func externalNoteDeliveryExpired(
        _ note: ExternalSessionNote, acceptedAt: Date, now: Date = Date(),
    ) -> Bool {
        // An exact original Goal and delegation keep an owner handback useful while the
        // target is unavailable. Its live bindings are still renewed before every effect.
        if note.delegationID != nil, note.targetGoalCreatedAt != nil {
            return false
        }
        return now.timeIntervalSince(acceptedAt) >= SessionNoteDesk.deliveryWindow
    }

    /// TC#387: a worker's non_goals mark follows the quoted block; `nonGoals` nil reads its contract, `[]` omits it.
    static func externalNoteText(
        _ note: ExternalSessionNote, request: OrchestratorMessageRequest, target: WorkspaceSession,
        fenceID: String? = nil, marked: Bool = true, nonGoals: [String]? = nil,
    ) -> String {
        let goals = nonGoals ?? CockpitWorkerLinks.shared.links[target.id]?.contract?.nonGoals
        let mark = SessionNoteNonGoals.workerMark(for: note.text, nonGoals: goals).map { "\n" + $0 } ?? ""
        return SessionInputSender.peer.typed(
            note.information(request, fenceID: fenceID, marked: marked) + mark, claude: target.isClaudeSession,
        )
    }

    /// The current text with each block ID found in `stored` and with the current key (with each TC#387 mark the
    /// note could carry, then without), the same without the TC#286 marking, then the one before the block
    /// (`legacyInformation`): a note an earlier build admitted and that still waits keeps its binding.
    static func externalNoteTexts(
        _ note: ExternalSessionNote, request: OrchestratorMessageRequest, target: WorkspaceSession,
        stored: String?,
    ) -> [String] {
        let ids = stored.map(CockpitRelayFence.storedIDs) ?? [nil]
        let asked = DelegationContract.nonGoalConflicts(in: note.text, nonGoals: [note.text]) // classes, not contract
        let marks = asked.reduce(into: [[String]]()) { sets, action in sets += sets.map { $0 + [action] } + [[action]] }
        let variants: [(Bool, [String])] = marks.map { (true, $0) } + [(true, []), (false, [])]
        return variants.flatMap { marked, goals in
            ids.map {
                externalNoteText(note, request: request, target: target, fenceID: $0, marked: marked, nonGoals: goals)
            }
        } + [SessionInputSender.peer.typed(note.legacyInformation(request), claude: target.isClaudeSession)]
    }

    /// Whether a stored native note intent still binds this note, target and authority in either text.
    static func externalNoteBindingMatches(
        _ note: ExternalSessionNote, request: OrchestratorMessageRequest, target: WorkspaceSession,
        authority: String?, digest: String, stored: String?,
    ) -> Bool {
        let identity = externalNoteIdentity(request, target: target, authority: authority)
        return externalNoteTexts(note, request: request, target: target, stored: stored).contains {
            nativeInstructionPayloadDigest(payloadIdentity: identity, text: $0) == digest
        }
    }

    private func projectExternalNote(
        _ receipt: OrchestratorMessageReceipt, native: NativeInstructionReceipt, store: OrchestratorMessageInbox,
    ) async {
        switch native.phase {
        case .accepted, .resultSubmitted, .verified:
            guard let turn = native.nativeTurnID, !turn.isEmpty, let delivered = await finishExternalNote(
                receipt, phase: .delivered, nativeTurnID: turn, store: store,
            ) else { return }
            await enqueueDeliveredExternalNoteAssessment(delivered, native: native)
        case .failed, .rejected:
            let reason = native.detail ?? "NATIVE_NOTE_REJECTED"
            if let failed = await finishExternalNote(receipt, phase: .failed, error: reason, store: store) {
                Self.recordExternalNoteFailure(failed, reason: reason, sessions: workspaceSessions)
            }
        case .unknown where receipt.phase == .sending:
            let err = "NATIVE_ACCEPTANCE_UNCONFIRMED"
            _ = await finishExternalNote(receipt, phase: .unknown, error: err, store: store)
        case .waiting where native.detail != nil:
            await recordExternalNoteWait(receipt, reason: native.detail ?? "", store: store)
        case .unknown, .waiting, .sending, .submitted: break
        }
    }

    static func recordExternalNoteFailure(
        _ receipt: OrchestratorMessageReceipt, reason: String, sessions: [WorkspaceSession], now: Date = Date(),
    ) {
        guard let notice = ExternalNoteFailureNotice.make(receipt: receipt, reason: reason, resolveSession: { id in
            sessions.first { $0.id.rawValue == id }.map { ($0.projectID, "\($0.project) · \($0.session)") }
        }, now: now), !CockpitFinishedWork.completions.contains(where: { $0.id == notice.eventID }) else { return }
        let src = InboxSource(label: notice.senderLabel, projectID: notice.projectID, sessionID: notice.senderSessionID)
        let event = InboxEvent(
            id: notice.eventID, kind: .failure, status: .failed, title: notice.title, body: notice.body,
            source: src, createdAt: notice.createdAt,
        )
        CockpitFinishedWork.completions = Array((CockpitFinishedWork.completions + [event]).suffix(200))
    }
}
