import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature

/// `cockpit_wait_for` in the app (`docs/adr/0068-cockpit-wait-for.md`): each pass reads the open waits
/// and decides them against receipts, the release channel and the open tiles off the main actor, hands
/// the one wake-up to the native instruction journal on it, and records the outcomes off it again. The
/// slot runs on every inbox change and in the 60 s safety net; it reports open work while a deadline
/// falls due within a minute or a sleeping waiter is resuming, so neither waits for the next net.
extension CockpitRootView {
    func runWaitConditionCycle(now: Date = Date()) async -> Bool {
        guard isPrimaryWindow, didBootstrapWorkspace else { return true }
        // Under the launch hold nothing wakes; the waits stay in the inbox for the next pass.
        guard !recoveryDecisionGate.holdsAutomaticWork else { return false }
        let inbox = DelegationInbox.standard
        let tiles = Set(workspaceSessions.map { $0.id.rawValue.uuidString.lowercased() })
        let facts = WaitConditionFacts(
            delegation: { WaitConditionFacts.delegation(inbox.externalReceipt(id: $0)) },
            release: { Self.waitReleaseFact($0) }, waiterExists: { tiles.contains($0.lowercased()) },
        )
        let decisions = await Task.detached(priority: .utility) {
            inbox.pruneWaitConditions(now: now)
            return inbox.openWaitConditions().map { ($0, WaitConditionEvaluator.decide($0, facts: facts, now: now)) }
        }.value
        var settled: [WaitSettlement] = []
        var pending = false
        for (condition, decision) in decisions {
            guard case let .settle(outcome, state, wake) = decision else {
                pending = pending || condition.deadline.timeIntervalSince(now) < 65
                continue
            }
            let delivery: WaitWake = if let wake {
                await wakeWaiter(condition, text: wake)
            } else {
                .queued
            }
            switch delivery {
            case .queued:
                settled.append(.init(id: condition.id, outcome: outcome, state: state))
                // A goal parked on this wait is set again beside the wake-up (TC#305).
                if wake != nil {
                    Task { await noteParkedGoalEvent(condition.waiterSessionID) }
                }
            case .resuming: pending = true
            case .unavailable where now.timeIntervalSince(condition.deadline) > WaitCondition.undeliverableGrace:
                settled.append(.init(id: condition.id, outcome: .waiterGone, state: state))
            case .unavailable: continue
            }
        }
        let recorded = settled
        let failed = await Task.detached(priority: .utility) { Self.settle(recorded, in: inbox, at: now) }.value
        return failed || pending
    }

    /// The wake-up goes through the native instruction journal under an intent derived from the wait:
    /// durable before the record settles, delivered across a restart, typed once. A crash in between
    /// finds the intent already journaled and only settles. A sleeping waiter is woken first and gets
    /// the input on a later pass, once it runs; a stopped one holds the wait open.
    private func wakeWaiter(_ condition: WaitCondition, text: String) async -> WaitWake {
        guard let tile = workspaceSessions.first(where: {
            $0.id.rawValue.uuidString.lowercased() == condition.waiterSessionID
        }) else { return .unavailable }
        let intent = CockpitBoardWaitingQuestions.stableUUID("wait-for/v1|" + condition.id).uuidString
        do {
            if try await NativeInstructionJournal.shared.lookup(intent) != nil {
                return .queued
            }
        } catch {
            return .unavailable
        }
        guard runtimeStore.runtime(for: tile.id)?.lifecycle.isRunning == true else {
            return wakeSleepingTargetForDelivery(tile.id) ? .resuming : .unavailable
        }
        let receipt = await enqueueNativeInstruction(
            intentID: intent, payloadIdentity: "wait-for", text: text, into: tile, sender: .cockpit,
        )
        guard ![.failed, .rejected, .unknown].contains(receipt.phase) else {
            CockpitOrchestrationLog.logger.notice("wait \(condition.id, privacy: .public) wake refused")
            return .unavailable
        }
        deliverQueuedInputs(explicitTarget: tile.id)
        return .queued
    }

    /// A note that reached the model settles the target's note waits on its sender: it was the wake-up. A goal
    /// parked there resumes with it (TC#305).
    func settleNoteWaits(sender: String, target: String) async {
        Task { await noteParkedGoalEvent(target) }
        await Task.detached(priority: .utility) {
            do {
                let settled = try DelegationInbox.standard.settleNoteWaits(
                    senderID: sender, targetID: target, at: Date(),
                )
                for condition in settled {
                    CockpitOrchestrationLog.logger.notice("wait \(condition.id, privacy: .public) settled: note")
                }
            } catch {
                CockpitOrchestrationLog.logger.error("note wait settle failed")
            }
        }.value
    }

    nonisolated static func waitReleaseFact(_ cwd: String) -> WaitConditionReleaseFact? {
        guard let store = try? ReleaseChannelStore.locate(URL(fileURLWithPath: cwd, isDirectory: true)),
              store.exists, let state = try? store.read() else { return nil }
        return WaitConditionReleaseFact(
            label: state.candidate?.label, phase: state.candidate?.phase.rawValue, isOpen: state.hasOpenCandidate,
            nextCandidateNumber: state.nextCandidateNumber,
            ended: WaitConditionReleaseFact.endedLabels(state.history.map { ($0.kind, $0.detail) }),
        )
    }

    /// True when a record could not be written; the next pass decides that wait again.
    private nonisolated static func settle(
        _ entries: [WaitSettlement],
        in inbox: DelegationInbox,
        at now: Date,
    ) -> Bool {
        var failed = false
        for entry in entries {
            do {
                try inbox.settleWaitCondition(entry.id, outcome: entry.outcome, observedState: entry.state, at: now)
                CockpitOrchestrationLog.logger.notice(
                    "wait \(entry.id, privacy: .public) settled: \(entry.outcome.rawValue, privacy: .public)",
                )
            } catch {
                CockpitOrchestrationLog.logger.error("wait \(entry.id, privacy: .public) settle failed")
                failed = true
            }
        }
        return failed
    }
}

private enum WaitWake {
    /// Durably in the journal (now or by an earlier pass): the record may settle.
    case queued
    /// The sleeping waiter is resuming; the next pass hands the input over.
    case resuming
    /// Stopped, paused or refused: the wait stays open and is tried again in the safety net.
    case unavailable
}

private struct WaitSettlement: Sendable {
    let id: String
    let outcome: WaitCondition.Outcome
    let state: String?
}

extension SessionNoteRouter.Route {
    /// Only a note the model has in its context replaces the wake-up; a held or unconfirmed relay does not.
    var reachedModel: Bool {
        self == .typed || self == .native || self == .relayed(.delivered)
    }
}
