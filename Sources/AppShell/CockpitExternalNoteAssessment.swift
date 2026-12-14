import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    /// A delivered peer note may refresh its own original task. The coordinator receives only the
    /// immutable target identity; note text never becomes an action or a native Goal transition.
    func enqueueDeliveredExternalNoteAssessment(
        _ receipt: OrchestratorMessageReceipt, native: NativeInstructionReceipt,
    ) async {
        guard let orchestration,
              let note = try? ExternalSessionNote.decode(receipt.request),
              let originalTarget = externalNoteSession(note, caller: receipt.request.caller)
        else { return }
        // Explicit owner handbacks already have a durable original-goal child before transport.
        // A read-only coordinator assessment cannot authorize it and must not start a second loop.
        guard note.resumeOriginalGoal != true else { return }
        guard case let .success(authority) = await sessionNoteAuthorityIdentityResult(
            note, caller: receipt.request.caller, target: originalTarget,
        ) else { return }
        guard let target = externalNoteSession(note, caller: receipt.request.caller),
              SessionGoalBinding(originalTarget).matches(target),
              originalTarget.effectiveHistoryAccountID == target.effectiveHistoryAccountID,
              Self.externalNoteBindingMatches(
                  note, request: receipt.request, target: target, authority: authority, digest: native.payloadDigest,
                  stored: NativeInstructionJournal.shared.records[native.intentID]?.text,
              ),
              let context = orchestration.currentContext(forSession: target.id),
              let identity = Self.deliveredExternalNoteAssessmentIdentity(
                  receipt: receipt, native: native, target: target, context: context,
              )
        else { return }
        // An owner handback is useful only for the exact blocked Goal it names. The owner text stays
        // peer information; a fresh coordinator assessment still decides whether an `.answer` is allowed.
        if let expectedCreatedAt = note.targetGoalCreatedAt {
            guard let sessionCommands, let threadID = target.threadID,
                  let taskGoalCreatedAt = orchestration.state.tasks.first(where: {
                      !$0.isArchived && $0.source.kind == .nativeGoal && $0.responsibleSession == identity
                          && $0.source.nativeGoalCreatedAt == expectedCreatedAt
                  })?.source.nativeGoalCreatedAt,
                  let goal = try? await sessionCommands.readThreadGoal(
                      accountID: target.accountID, threadID: threadID,
                  ), Self.ownerHandoffGoalMatches(
                      note: note, expectedCreatedAt: expectedCreatedAt, taskGoalCreatedAt: taskGoalCreatedAt,
                      goalCreatedAt: goal.createdAt, goalState: goal.state,
                  ) else {
                await orchestration.noteInChat(
                    "Owner-Handback \(receipt.request.id) ist nicht mehr an das ursprüngliche blockierte Goal "
                        + "gebunden; keine automatische Fortsetzung.",
                )
                return
            }
        }
        orchestration.enqueueInformationAssessment(sessionIDs: [identity.sessionID], matching: identity)
    }

    /// A goal-created timestamp binds a receipt to one existing Goal without making an owner response
    /// executable. Legacy peer notes have no Goal binding and retain their existing assessment behavior.
    static func ownerHandoffGoalMatches(
        note: ExternalSessionNote, expectedCreatedAt: Int64, taskGoalCreatedAt: Int64?, goalCreatedAt: Int64?,
        goalState: CodexThreadGoalState,
    ) -> Bool {
        note.delegationID != nil && note.targetGoalCreatedAt == expectedCreatedAt
            && taskGoalCreatedAt == expectedCreatedAt && goalCreatedAt == expectedCreatedAt && goalState == .blocked
    }

    static func deliveredExternalNoteAssessmentIdentity(
        receipt: OrchestratorMessageReceipt, native: NativeInstructionReceipt,
        target: WorkspaceSession, context: OrchestrationSessionContext,
    ) -> OrchestrationSessionIdentity? {
        guard receipt.phase == .delivered,
              let nativeTurnID = native.nativeTurnID, !nativeTurnID.isEmpty,
              receipt.nativeChatID == nativeTurnID,
              [.accepted, .resultSubmitted, .verified].contains(native.phase),
              native.target.sessionID == target.id,
              native.target.projectID == target.projectID,
              native.target.accountID == target.accountID,
              native.target.threadID == target.threadID,
              context.identity.sessionID == target.id,
              context.identity.projectID == target.projectID,
              context.identity.accountID == target.accountID,
              context.identity.threadID == target.threadID,
              context.workingDirectory.standardizedFileURL.resolvingSymlinksInPath().path
              == URL(fileURLWithPath: target.path).standardizedFileURL.resolvingSymlinksInPath().path
        else { return nil }
        return context.identity
    }
}
