import CockpitInboxFeature
import Foundation
import ProjectFeature

@MainActor
enum CockpitBulkGoalResumeControl {
    static var inFlight = Set<String>()
    static var authorizations: [String: BulkGoalResumeAuthorization] = [:]
}

extension CockpitRootView {
    /// Drains only explicit finite sweeps through the existing control-cycle consumer.
    /// Returns whether unfinished work of its kind remains or could not be judged (`CockpitControlSlots`).
    @discardableResult
    func runBulkGoalResumeCycle() async -> Bool {
        guard isPrimaryWindow, didBootstrapWorkspace else { return true }
        return await runBulkGoalResumeCycle(inbox: BulkGoalResumeInbox(inbox: .standard))
    }

    /// Under the launch hold a sweep stays queued: none of its members is captured or refused.
    @discardableResult
    func runBulkGoalResumeCycle(inbox: BulkGoalResumeInbox) async -> Bool {
        guard !recoveryDecisionGate.holdsAutomaticWork else { return true }
        do {
            let receipts = try await Task.detached(priority: .utility) { try inbox.receipts() }.value
            for receipt in receipts where ![.finished, .unknown].contains(receipt.phase) {
                guard CockpitBulkGoalResumeControl.inFlight.insert(receipt.request.id).inserted else { continue }
                defer { CockpitBulkGoalResumeControl.inFlight.remove(receipt.request.id) }
                try await advanceBulkGoalResume(receipt, inbox: inbox)
            }
            return receipts.contains { ![.finished, .unknown].contains($0.phase) }
        } catch {
            CockpitOrchestrationLog.logger.error("bulk-goal-resume receipt read/write failed")
            return true
        }
    }

    private func advanceBulkGoalResume(
        _ receipt: BulkGoalResumeReceipt, inbox: BulkGoalResumeInbox,
    ) async throws {
        var current = receipt
        if current.phase == .capturing {
            var interrupted = current
            interrupted.phase = .unknown
            for index in interrupted.items.indices where !interrupted.items[index].outcome.isTerminal {
                interrupted.items[index].finish(.unknown, "SNAPSHOT_INTERRUPTED_BEFORE_DISPATCH: no child submitted.")
            }
            interrupted.detail = "SNAPSHOT_INTERRUPTED: no recapture or replay; inspect original sessions."
            _ = try await saveBulkGoalResume(interrupted, replacing: current, inbox: inbox)
            return
        }
        if current.phase == .queued {
            current = try await captureAndPersistBulkGoalResume(current, inbox: inbox)
        }
        guard current.phase == .running else { return }
        for index in current.items.indices where !current.items[index].outcome.isTerminal {
            let before = current
            current.items[index] = await advanceBulkGoalResumeItem(current.items[index], request: current.request)
            current = try await saveBulkGoalResume(current, replacing: before, inbox: inbox)
        }
        if current.items.allSatisfy(\.outcome.isTerminal) {
            var done = current; done.phase = .finished
            done.detail = "All frozen members have outcomes; inspect counts and each item for partial failures."
            _ = try await saveBulkGoalResume(done, replacing: current, inbox: inbox)
        }
    }

    private func captureAndPersistBulkGoalResume(
        _ receipt: BulkGoalResumeReceipt, inbox: BulkGoalResumeInbox,
    ) async throws -> BulkGoalResumeReceipt {
        var current = receipt
        current = try await saveBulkGoalResume(freezeBulkGoalResume(current), replacing: current, inbox: inbox)
        for index in current.items.indices {
            let before = current
            let item = current.items[index]
            if let session = allWorkspaceSessions.first(where: { $0.id.rawValue.uuidString == item.sessionID }) {
                current.items[index] = await captureBulkGoalResumeItem(item, session: session)
            } else {
                current.items[index].finish(.refused, "TARGET_CLOSED_DURING_SNAPSHOT")
            }
            if current.request.preview, current.items[index].resume != nil,
               current.items[index].outcome == .pending {
                current.items[index].finish(.preview, "ELIGIBLE: final input/owner fences renewed on execution.")
            }
            current = try await saveBulkGoalResume(current, replacing: before, inbox: inbox)
        }
        var captured = current
        captured.snapshotCompletedAt = Date()
        captured.phase = captured.items.allSatisfy(\.outcome.isTerminal) ? .finished : .running
        current = try await saveBulkGoalResume(captured, replacing: current, inbox: inbox)
        return current
    }

    private func advanceBulkGoalResumeItem(
        _ original: BulkGoalResumeItem, request: BulkGoalResumeRequest,
    ) async -> BulkGoalResumeItem {
        let coordinator = BulkGoalResumeCoordinator(inbox: .standard)
        var item = original
        do {
            let observation = item
            item = try await Task.detached(priority: .utility) { try coordinator.observe(observation) }.value
            guard !item.outcome.isTerminal, !item.awaitsChildOutcome else { return item }
            if request.externalAgentID != nil, !ExternalAgentControlSetting.isOn {
                throw SessionControlRefusal.externalNotAllowed
            }
            try requireBulkGoalResumeItem(item)
            guard let session = revivedSession(where: { $0.id.rawValue.uuidString == item.sessionID }),
                  let thread = session.threadID, let commands = sessionCommands, let resume = item.resume,
                  let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread),
                  goal.state.rawValue == item.nativeState, [.blocked, .usageLimited].contains(goal.state),
                  Self.matchesResumeGoal(resume, goal: goal), item.tokenBudget == goal.tokenBudget else {
                throw NativeControlError("GOAL_CHANGED_OR_PROTECTED: frozen native Goal/state drift.")
            }
            await CockpitSupersededGuard.shared.refresh()
            try requireNotSuperseded(session) // TC#244: a bulk resume never continues a replaced delegation
            try requireBulkGoalResumeItem(item)
            if request.externalAgentID != nil, !ExternalAgentControlSetting.isOn {
                throw SessionControlRefusal.externalNotAllowed
            }
            let frozen = item
            return try await Task.detached(priority: .utility) { try coordinator.advance(frozen) }.value
        } catch { item.finish(.refused, error.localizedDescription); return item }
    }

    private func saveBulkGoalResume(
        _ next: BulkGoalResumeReceipt, replacing old: BulkGoalResumeReceipt, inbox: BulkGoalResumeInbox,
    ) async throws -> BulkGoalResumeReceipt {
        try await Task.detached(priority: .utility) { try inbox.save(next, replacing: old) }.value
    }
}
