import CockpitInboxFeature
import CodexAPI
import Foundation
import ProjectFeature

/// Additional binding of a child to its frozen parent; existing native input/STOP guards still apply.
struct BulkGoalResumeAuthorization {
    let item: BulkGoalResumeItem?
    let current: @MainActor @Sendable () -> Bool

    func validate(_ goal: CodexThreadGoalSnapshot) throws {
        guard let item else { return }
        guard goal.state.rawValue == item.nativeState, [.blocked, .usageLimited].contains(goal.state),
              item.tokenBudget == goal.tokenBudget else {
            throw NativeControlError("BULK_GOAL_STATE_CHANGED: original snapshot no longer eligible.")
        }
    }
}

extension CockpitRootView {
    func loadBulkGoalResumeAuthorization(_ request: SessionReopenRequest) async throws {
        guard let session = revivedSession(where: { CockpitSessionReopenControl.matches(request, $0) }) else {
            // Every reopen passes here, bulk or not: naming a bulk child sent a diagnosis to a marker
            // that never existed (TC lead, 31.10.2026).
            throw NativeControlError("TARGET_CHANGED: account/session/thread/CWD mismatch.")
        }
        CockpitBulkGoalResumeControl.authorizations[request.id] = try await bulkGoalResumeAuthorization(
            request, session: session,
        )
    }

    func requireBulkGoalResumeAuthorization(_ request: SessionReopenRequest) throws {
        guard CockpitBulkGoalResumeControl.authorizations[request.id]?.current() ?? true else {
            throw NativeControlError("BULK_AUTHORITY_OR_HISTORY_CHANGED")
        }
    }

    /// Called by the individual consumer once; disk reads never run on the main actor.
    func bulkGoalResumeAuthorization(
        _ request: SessionReopenRequest, session: WorkspaceSession,
    ) async throws -> BulkGoalResumeAuthorization {
        let parent = try await Task.detached(priority: .utility) {
            try BulkGoalResumeInbox(inbox: .standard).receipts().first { receipt in
                receipt.items.contains { $0.resume?.id == request.id || $0.reopen?.id == request.id }
            }
        }.value
        guard let parent else { return BulkGoalResumeAuthorization(item: nil, current: { true }) }
        guard !parent.request.preview, parent.phase == .running,
              let item = parent.items.first(where: { $0.resume?.id == request.id || $0.reopen?.id == request.id }),
              !item.outcome.isTerminal,
              item.resume?.hasSameIntent(as: request) == true || item.reopen?.hasSameIntent(as: request) == true
        else { throw NativeControlError("BULK_CHILD_BINDING_CHANGED") }
        if item.resume?.id == request.id {
            let ambiguous = try await Task.detached(priority: .utility) {
                try SessionReopenInbox(inbox: .standard, resumesGoal: true).receipts().contains {
                    $0.request.id != request.id && $0.request.sessionID == request.sessionID
                        && $0.request.accountID == request.accountID
                        && $0.request.expectedThreadID == request.expectedThreadID
                        && $0.request.resumeGoalCreatedAt == request.resumeGoalCreatedAt
                        && $0.request.resumeGoalObjectiveSHA256 == request.resumeGoalObjectiveSHA256
                        && [.queued, .opening, .unknown].contains($0.phase)
                }
            }.value
            guard !ambiguous else { throw NativeControlError("PRIOR_PENDING_OR_UNKNOWN") }
        }
        let current: @MainActor @Sendable () -> Bool = {
            (parent.request.externalAgentID == nil || ExternalAgentControlSetting.isOn)
                && allWorkspaceSessions.contains {
                    $0.id == session.id && $0.accountID == session.accountID && $0.threadID == item.threadID
                        && $0.path == item.cwd
                        && $0.effectiveHistoryAccountID.rawValue.uuidString == item.historyAccountID
                        && $0.projectID.rawValue.uuidString == item.projectID
                }
        }
        guard current() else { throw NativeControlError("BULK_AUTHORITY_OR_HISTORY_CHANGED") }
        return BulkGoalResumeAuthorization(item: item, current: current)
    }
}
