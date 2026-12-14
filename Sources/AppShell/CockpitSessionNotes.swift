import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import SessionFeature
import SessionInsightFeature

/// How a coordination note reaches its target. A Claude tile takes it over its own socket as a
/// note of another session beside its input line, an OpenCode tile queued over its own API (F-A);
/// any other tile, or a Claude tile whose socket does not take it, gets it typed with the note header
/// once its input is ready (never into a working agent or a draft of the user).
struct SessionNoteRouter {
    enum Route: Equatable {
        /// Over the tile's own socket: delivered, held for the user's approval there, or sent
        /// without proof.
        case relayed(SessionRelayOutcome)
        case typed
        case native
        /// Not now (the tile starts, works or holds a draft); the next round tries again.
        case later
    }

    let relay: @MainActor (String) async -> SessionRelayOutcome
    let isReady: @MainActor () async -> Bool
    let type: @MainActor (String) async throws -> Void

    @MainActor
    func deliver(_ message: String, isClaude: Bool) async -> Route {
        if isClaude {
            let outcome = await relay(message)
            switch outcome {
            case .notYet: return .later
            case .unavailable: break
            case .delivered, .held, .unconfirmed: return .relayed(outcome)
            }
        }
        guard await isReady() else { return .later }
        do {
            try await type(SessionInputSender.peer.typed(message, claude: isClaude))
            return .typed
        } catch {
            return .later
        }
    }

    /// What the orchestrator's chat keeps of a note: who wrote to whom and whether it arrived, never
    /// the note's words, which are an agent's and no part of the user's trusted conversation.
    static func chatNote(_ route: Route, from sender: String, to target: String) -> (text: String, failed: Bool)? {
        switch route {
        case .typed, .native, .relayed(.delivered):
            (String(localized: "Notiz von \(sender) an \(target) zugestellt.", bundle: .main), false)
        case .relayed(.held):
            (
                String(localized: "Notiz von \(sender) an \(target) wartet dort auf deine Freigabe.", bundle: .main),
                false,
            )
        case .relayed(.unconfirmed):
            (String(localized: "Notiz von \(sender) an \(target) gesendet, aber nicht bestätigt.", bundle: .main), true)
        case .relayed, .later:
            nil
        }
    }
}

extension CockpitRootView {
    /// Notes from `cockpit_note`: checked again off the main actor against the app's own sessions
    /// (same project, size cap, the sender resolved as the helper did), then throttled per sender,
    /// held in memory for their target and delivered.
    func deliverSessionNotes(now: Date = Date()) async {
        // Under the launch hold a note stays in the inbox; nothing is admitted toward a session.
        guard !recoveryDecisionGate.holdsAutomaticWork else { return }
        let inbox = DelegationInbox.standard
        let pending = await Task.detached(priority: .utility) { inbox.pendingNotes() }.value
        for original in pending {
            let intent = "session-note:" + original.request.id
            do {
                let saved = try await NativeInstructionJournal.shared.lookup(intent)
                let projected = NativeInstructionJournal.shared.records[intent]
                let stored = (projected?.receipt.revision ?? -1) > (saved?.receipt.revision ?? -1)
                    ? projected : saved
                // A stale inbox snapshot may resume after another pass recorded and finished it.
                // No await may separate this reconciliation from the new desk admission below.
                if try Self.reconcileNativeSessionNote(
                    original, record: stored, inbox: inbox, desk: &CockpitSessionInsight.desk,
                ) {
                    continue
                }
                try inbox.requireUnchangedNote(original)
                // Only on real change (TC#81): the inbox keeps an admitted note until its delivery, and every
                // pass rebuilt all session rows to check it again, which `take` then ignores for a note it
                // already holds. The desk's copy of these exact bytes was checked at intake; delivery checks
                // the target again (`deliverPendingNotes`).
                if Self.deskHolds(original) {
                    continue
                }
            } catch {
                let (id, detail) = (original.request.id, String(describing: error))
                CockpitOrchestrationLog.logger.error(
                    "note \(id, privacy: .public) reconciliation held: \(detail, privacy: .public)",
                )
                continue
            }
            let entries = sessionInsightEntries()
            let checked = SessionNoteRules.check(original.request, among: entries, now: now)
            let check = SessionNoteCheck(
                request: checked.request, sender: checked.sender, result: checked.result, receipt: original,
            )
            for decision in CockpitSessionInsight.desk.take([check], now: now, refusing: outwardStepIntoChat) {
                settleAndAcknowledge(decision, pending: [original], inbox: inbox)
            }
        }
        deliverPendingNotes(now: now, inbox: inbox)
    }

    static func deskHolds(_ note: PendingSessionNote, desk: SessionNoteDesk = CockpitSessionInsight.desk) -> Bool {
        desk.pending.contains { $0.id == note.request.id && $0.receipt == note }
    }

    /// A chat's steps outside are the user's to approve in the chat (ADR 0026); no note asks for one.
    private func outwardStepIntoChat(_ admitted: SessionNoteRules.Admitted) -> SessionNoteRefusal? {
        guard let target = workspaceSessions.first(where: { $0.id.rawValue.uuidString == admitted.target.id }),
              CockpitChats.refusesOutwardStep(
                  admitted.text, userDirected: false, fromSession: true, intoChat: isChatSession(target.id),
              )
        else { return nil }
        return .outwardStep
    }

    /// Logs the decision; a refused sender hears why once per throttle window, as the Cockpit's notice.
    private func settle(_ decision: SessionNoteDesk.Decision) {
        switch decision {
        case let .accepted(note):
            let (sender, target) = (note.admitted.sender.id, note.admitted.target.id)
            CockpitOrchestrationLog.logger.notice(
                "note \(note.id, privacy: .public) from \(sender, privacy: .public) to \(target, privacy: .public)",
            )
            if let mark = SessionNoteNonGoals.workerMark(
                for: note.admitted.text, nonGoals: note.admitted.target.workerNonGoals, from: note.admitted.sender,
            ), let worker = workspaceSessions.first(where: { $0.id.rawValue.uuidString == target }) {
                CockpitWorkerLinks.shared.queue(mark, for: worker.id, sender: .cockpit)
            }
            if SessionNoteRules.isLeadToLead(sender: note.admitted.sender, target: note.admitted.target) {
                let route = note.admitted.sender.project + " → " + note.admitted.target.project
                CockpitOrchestrationLog.logger.notice(
                    "cross-project lead note \(note.id, privacy: .public): \(route, privacy: .public)",
                )
            }
        case let .refused(id, refusal, tell):
            let reason = refusal.errorDescription ?? String(describing: refusal)
            CockpitOrchestrationLog.logger.notice("note \(id, privacy: .public) refused: \(reason, privacy: .public)")
            guard let tell, let session = workspaceSessions.first(where: { $0.id.rawValue.uuidString == tell.id })
            else { return }
            CockpitWorkerLinks.shared.queue(
                "[Cockpit] Deine Notiz \(id) ist nicht zugestellt: \(reason) Weitere abgelehnte Notizen der "
                    + "nächsten 10 Minuten meldet das Cockpit nicht.",
                for: session.id, sender: .cockpit,
            )
        }
    }

    private func settleAndAcknowledge(
        _ decision: SessionNoteDesk.Decision, pending: [PendingSessionNote], inbox: DelegationInbox,
    ) {
        settle(decision)
        guard case let .refused(id, _, _) = decision,
              let note = pending.first(where: { $0.request.id == id }) else { return }
        do {
            try inbox.acknowledgeNote(note)
        } catch {
            let detail = String(describing: error)
            CockpitOrchestrationLog.logger.error(
                "note \(id, privacy: .public) refused acknowledgement failed: \(detail, privacy: .public)",
            )
        }
    }

    /// Hands each waiting note to its target once that takes it, one note per tile at a time.
    func deliverPendingNotes(now: Date = Date(), inbox: DelegationInbox = .standard) {
        let expired = CockpitSessionInsight.desk.expire(now: now)
        for note in expired.filter({ acknowledge($0, inbox: inbox, outcome: "expired") }) {
            CockpitOrchestrationLog.logger.notice("note \(note.id, privacy: .public) dropped: not taken in time")
        }
        for note in CockpitSessionInsight.desk.pending {
            guard let target = workspaceSessions.first(where: { $0.id.rawValue.uuidString == note.admitted.target.id })
            else {
                guard acknowledge(note, inbox: inbox, outcome: "target_gone") else { continue }
                CockpitSessionInsight.desk.finish(note.id, receipt: note.receipt)
                CockpitOrchestrationLog.logger.notice("note \(note.id, privacy: .public) dropped: its tile is gone")
                continue
            }
            guard !CockpitSessionInsight.delivering.contains(target.id) else { continue }
            guard let lifecycle = runtimeStore.runtime(for: target.id)?.lifecycle, lifecycle.isRunning else {
                // A sleeping target wakes first; the note stays on the desk and is handed over once.
                wakeSleepingTargetForDelivery(target.id)
                continue
            }
            CockpitSessionInsight.delivering.insert(target.id)
            Task {
                defer { CockpitSessionInsight.delivering.remove(target.id) }
                let route: SessionNoteRouter
                    .Route = if let native = await deliverCodexPendingNote(note, to: target) {
                    native
                } else {
                    await noteRouter(note, for: target, lifecycle: lifecycle)
                        .deliver(note.message, isClaude: target.isClaudeSession)
                }
                guard route != .later else { return }
                await recordNote(note, route: route, target: target)
                if route.reachedModel {
                    await settleNoteWaits(sender: note.admitted.sender.id, target: note.admitted.target.id)
                }
                guard acknowledge(note, inbox: inbox, outcome: "routed") else { return }
                CockpitSessionInsight.desk.finish(note.id, receipt: note.receipt)
            }
        }
    }

    /// The inbox copy is removed only once the app has recorded a terminal outcome. A failed
    /// acknowledgement leaves it in place for the next launch, where normal admission runs again.
    private func acknowledge(_ note: SessionNoteDesk.Pending, inbox: DelegationInbox, outcome: String) -> Bool {
        guard let receipt = note.receipt else { return true }
        do {
            try inbox.acknowledgeNote(receipt)
            return true
        } catch {
            let detail = String(describing: error)
            CockpitOrchestrationLog.logger.error(
                "note \(note.id, privacy: .public) \(outcome, privacy: .public) ack failed: \(detail, privacy: .public)",
            )
            return false
        }
    }

    private func noteRouter(
        _ note: SessionNoteDesk.Pending, for target: WorkspaceSession, lifecycle: TerminalLifecycleController,
    ) -> SessionNoteRouter {
        let id = target.id
        if target.isOpenCodeSession {
            return openCodeNoteRouter("session-note:" + note.id, target: target)
        }
        return SessionNoteRouter(
            relay: { text in
                // TC#302: a note held past its minute gets a socket marked refusing again.
                if target.isClaudeSession, let pid = runtimeStore.runtime(for: id)?.lifecycle.processIdentifier {
                    let admitted = note.expiresAt.addingTimeInterval(-SessionNoteDesk.deliveryWindow)
                    NoteChannelReopen.reopen(note: note.id, admittedAt: admitted, tile: id, pid: pid)
                }
                return await relayOverOwnChannel(text, sender: .peer, to: target)
            },
            isReady: { await takesNote(target, lifecycle: lifecycle) },
            type: { typed in
                let links = CockpitWorkerLinks.shared
                links.deliveringInputs.insert(id)
                defer {
                    links.deliveringInputs.remove(id)
                    links.lastInputAt[id] = Date()
                }
                // Out of view the mirror cannot show the input gone; the transcript can.
                let receipt = lifecycle.showsLiveScreen ? nil : transcriptReceipt(for: typed, in: target)
                try await Self.typeIntoClaude(
                    typed, sessionID: id, store: runtimeStore, submissionConfirmed: receipt,
                    conditions: .init(instructionID: "session-note:" + note.id, check: typingCheck(id)),
                )
            },
        )
    }

    /// F-A: a note for an OpenCode tile is queued into its own inbox behind a form or turn, never typed;
    /// not admitted, it stays on the desk for the next round.
    func openCodeNoteRouter(_ key: String, target: WorkspaceSession) -> SessionNoteRouter {
        SessionNoteRouter(relay: { _ in .unavailable }, isReady: { true }, type: { typed in
            guard await admitIntoOpenCode(typed, key: key, to: target) else { throw SessionInputNotReady() }
        })
    }

    /// Typed like a queued input, after the inputs already waiting there, never as a Codex tile's
    /// first input (it would start the thread) and only once the tile's input is ready.
    private func takesNote(_ target: WorkspaceSession, lifecycle: TerminalLifecycleController) async -> Bool {
        let links = CockpitWorkerLinks.shared
        guard links.inputs[target.id]?.isEmpty ?? true, !links.deliveringInputs.contains(target.id),
              links.awaitingThread[target.id] == nil, !Self.waitsForThread(target),
              Date().timeIntervalSince(links.lastInputAt[target.id] ?? .distantPast) > 15
        else { return false }
        return await takesQueuedInput(target, lifecycle: lifecycle)
    }

    private func recordNote(
        _ note: SessionNoteDesk.Pending, route: SessionNoteRouter.Route, target: WorkspaceSession,
    ) async {
        let channel = String(describing: route)
        CockpitOrchestrationLog.logger.notice("note \(note.id, privacy: .public) routed: \(channel, privacy: .public)")
        guard let chat = SessionNoteRouter.chatNote(
            route, from: note.admitted.sender.name, to: note.admitted.target.name,
        ) else { return }
        await orchestration?.noteSessionEvent(
            chat.text, sessionID: target.id, sessionTitle: "\(target.project) · \(target.session)",
            failed: chat.failed, event: true,
        )
    }
}
