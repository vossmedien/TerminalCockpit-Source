import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    /// A held lead's input waits for the user, who was told it arrives (ADR 0055 point 21).
    /// A session whose runtime switch is in flight also keeps its inputs: the switch stopped the
    /// source on purpose and starts the target itself, so a message here is not overdue (4.11.2026).
    private func targetKeepsWaitingInputs(_ session: SessionID) -> Bool {
        let lifecycle = runtimeStore.runtime(for: session)?.lifecycle
        return Self.keepsQueuedInputs(
            running: lifecycle?.isRunning == true, starting: lifecycle?.state == .starting,
            leadHeld: leadIsHeld(session),
            restorationPending: workspaceSessions.first { $0.id == session }?.restoration == .pending,
            switchInFlight: CockpitRuntimeSwitchTransactions.held.contains(session),
        )
    }

    /// The one rule for a queued input that has outlived its deadline: it stays while its target can
    /// still take it — running, starting, a lead its account holds, awaiting restoration, or inside a
    /// runtime switch that restarts this very tile. Anything else is an expired input, named once.
    nonisolated static func keepsQueuedInputs(
        running: Bool, starting: Bool, leadHeld: Bool, restorationPending: Bool, switchInFlight: Bool,
    ) -> Bool {
        running || starting || leadHeld || restorationPending || switchInFlight
    }

    /// True or false when following the lead decides; nil leaves it to the target. A message on its way
    /// to the current lead is not overdue at the tile it leaves; without any way there it ends honestly.
    private func followKeepsInput(_ receipt: NativeInstructionReceipt) -> Bool? {
        switch projectLeadInputRoute(receipt) {
        case .stays: nil
        case .sameLead, .currentLead: true
        case .awaitsRebind:
            receipt.projectLead.flatMap {
                orchestration?.projectLeadAssignmentStatus(for: $0.projectID)
            } == .unresolved
        }
    }

    /// A lead released from its hold wakes for the user's message in this very pass; it was told the
    /// message arrives then. A tile that cannot start falls through, and the message ends honestly.
    private func leadWakesForUser(_ session: SessionID, sender: SessionInputSender) -> Bool {
        guard sender == .user, isProjectLeadTile(session),
              let tile = workspaceSessions.first(where: { $0.id == session }), tile.isClaudeSession
        else { return false }
        return Self.permitsDormantProjectLeadReattachment(
            stopped: scopeStopped(tile), manuallyPaused: CockpitManualGoalPauses.holds(tile),
            accountBlocked: accountHold(tile.accountID) != nil, alreadyRunning: false,
            restorationPending: Self.leadAwaitsRestoration(tile),
            switchInFlight: CockpitRuntimeSwitchTransactions.held.contains(tile.id),
        )
    }

    /// A waiting input whose target never starts expires once. The sender gets an instruction
    /// receipt and an orchestration event; a durable native intent becomes `rejected` with the
    /// expiry reason, so the journal never shows it as silently waiting or as sent twice.
    func expireWaitingInputs(now: Date = Date()) {
        guard didBootstrapWorkspace else { return }
        let links = CockpitWorkerLinks.shared
        let journal = NativeInstructionJournal.shared
        let expired = links.expireWaitingInputs(now: now) { session, entry in
            if let receipt = entry.nativeIntentID.flatMap({ journal.records[$0]?.receipt }),
               let keeps = followKeepsInput(receipt) {
                return keeps
            }
            if targetKeepsWaitingInputs(session) || leadWakesForUser(session, sender: entry.sender) {
                return true
            }
            guard let intent = entry.nativeIntentID,
                  let record = journal.records[intent], record.receipt.phase == .waiting
            else { return false }
            return [.planned, .launching].contains(record.receipt.launchState)
        }
        for (session, entry) in expired {
            let title = workspaceSessions.first(where: { $0.id == session })?.session ?? session.rawValue.uuidString
            CockpitInstructionReceipts.noteExpired(entry.text, in: session)
            if let intent = entry.nativeIntentID,
               journal.records[intent]?.receipt.phase == .waiting {
                Task {
                    _ = try? await journal.transition(
                        intent, to: .rejected,
                        detail: "ABGELAUFEN: Ziel startete nicht innerhalb von "
                            + "\(Int(CockpitWorkerLinks.waitingInputTTL / 3600)) h; nichts zugestellt.",
                    )
                }
            }
            Task {
                await orchestration?.noteSessionEvent(
                    "Eingabe an \(title) ist nach \(Int(CockpitWorkerLinks.waitingInputTTL / 3600)) h "
                        + "abgelaufen, weil das Ziel nicht startete; nichts zugestellt.",
                    sessionID: session, sessionTitle: title, failed: true, reached: false, event: true,
                )
            }
            CockpitOrchestrationLog.logger.notice(
                "queued input for \(session.rawValue, privacy: .public) expired: target never started",
            )
        }
    }
}
