import AutomationDomain
import CoreDomain
import Foundation
import InboxFeature

extension SchedulingController {
    @discardableResult
    func transition(
        _ run: ScheduledRun, status: ScheduledRun.Status, reason: String?, now: Date,
        receiptID: String? = nil, workPackageIDs: [UUID]? = nil,
    ) async throws -> ScheduledRun {
        let nextReceipt = receiptID ?? run.receiptID
        let nextPackages = workPackageIDs.map { $0.map { OrchestrationWorkPackageID(rawValue: $0) } }
            ?? run.workPackageIDs
        let boundedReason = reason.map { String($0.prefix(4000)) }
        if run.status == status, run.reason == boundedReason,
           run.receiptID == nextReceipt, run.workPackageIDs == nextPackages {
            return run
        }
        var changed = run
        changed.status = status
        changed.reason = boundedReason
        changed.receiptID = nextReceipt
        changed.workPackageIDs = nextPackages
        changed.updatedAt = now
        changed.finishedAt = status.isTerminal ? now : nil
        changed.revision += 1
        try await persistence.saveScheduledRun(changed, expectedRevision: run.revision)
        try await publish(changed)
        if status == .verified {
            try await finishPlanIfNeeded(changed)
        }
        return changed
    }

    func record(_ result: ScheduledDelivery, for run: ScheduledRun, now: Date) async throws {
        switch result {
        case let .queued(receipt, packages):
            try await transition(
                run, status: .queued, reason: "In Warteschlange; native Annahme noch offen.",
                now: now, receiptID: receipt, workPackageIDs: packages,
            )
        case let .accepted(receipt, packages):
            try await transition(
                run,
                status: .accepted,
                reason: nil,
                now: now,
                receiptID: receipt,
                workPackageIDs: packages,
            )
        case let .working(receipt):
            try await transition(run, status: .working, reason: nil, now: now, receiptID: receipt)
        case let .resultSubmitted(receipt, detail):
            try await transition(run, status: .resultSubmitted, reason: detail, now: now, receiptID: receipt)
        case let .verified(receipt, detail):
            try await transition(run, status: .verified, reason: detail, now: now, receiptID: receipt)
        case let .waiting(reason):
            // A prior sending intent must never become resendable because its reconciliation waits.
            let status = [.sending, .deliveryUnknown].contains(run.status) ? .deliveryUnknown : run.status
            try await transition(run, status: status, reason: reason, now: now)
        case let .failed(reason): try await transition(run, status: .failed, reason: reason, now: now)
        case let .unknown(reason, receipt):
            try await transition(run, status: .deliveryUnknown, reason: reason, now: now, receiptID: receipt)
        }
    }

    func publish(_ run: ScheduledRun) async throws {
        let id = "scheduled-run|" + run.id
        let previous = try await inbox.inboxItem(id: id)
        let status = inboxStatus(for: run)
        var source = InboxSource(
            label: "Geplante Aktion",
            scheduleID: run.scheduleID,
            runID: run.id,
            workPackageID: run.workPackageIDs.first,
        )
        switch run.actionSnapshot.target {
        case let .session(target):
            source.projectID = target.projectID
            source.sessionID = target.sessionID
            source.accountID = target.accountID
            source.threadID = target.threadID
        case let .project(id): source.projectID = id
        case let .orchestrator(id): source.projectID = id
        }
        let event = InboxEvent(
            id: id, kind: run.status == .failed ? .failure : .schedule, status: status,
            title: run.actionSnapshot.title, body: run.reason ?? "Status: \(run.status.rawValue)", source: source,
            createdAt: run.claimedAt, updatedAt: run.updatedAt, revision: previous.map { $0.event.revision + 1 } ?? 0,
        )
        if let previous, previous.event.status == event.status, previous.event.body == event.body {
            return
        }
        try await inbox.upsertInboxEvent(event, expectedRevision: previous?.event.revision)
        inboxDidChange()
    }

    private func inboxStatus(for run: ScheduledRun) -> InboxEvent.Status {
        switch run.status {
        case .claimed, .waiting, .queued: .waiting
        case .sending, .accepted, .working: .working
        case .resultSubmitted: .informational
        case .missed: run.actionSnapshot.missedPolicy == .ask ? .waiting : .resolved
        case .verified, .cancelled: .resolved
        case .failed: .failed
        case .deliveryUnknown: .unknown
        }
    }

    private func finishPlanIfNeeded(_ run: ScheduledRun) async throws {
        guard var action = try await persistence.schedule(id: run.scheduleID),
              action.revision == run.scheduleRevision else { return }
        let once = if case .once = action.rule {
            true
        } else {
            false
        }
        guard once || action.stopWhenVerified || action.maximumRuns.map({ action.claimedRunCount >= $0 }) == true else {
            return
        }
        let revision = action.revision
        action.status = .completed
        action.nextRunAt = nil
        action.updatedAt = run.updatedAt
        action.revision += 1
        try await persistence.saveSchedule(action, expectedRevision: revision)
    }
}
