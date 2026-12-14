import CockpitInboxFeature
import CodexAPI
import CoreDomain
import CryptoKit
import Foundation
import ProjectFeature
import SessionFeature

struct OwnerHandbackResumeWait: LocalizedError {
    let reason: String
    var errorDescription: String? {
        "OWNER_HANDBACK_WAIT: " + reason
    }
}

extension CockpitRootView {
    /// Capture the original Goal before note transport. The existing consumer waits for native
    /// delivery; a crash between delivery and its projection cannot lose this durable child.
    func prepareOwnerHandbackResume(
        _ receipt: OrchestratorMessageReceipt, note: ExternalSessionNote,
        target: WorkspaceSession, authority: String?,
    ) async throws {
        guard note.resumeOriginalGoal == true else { return }
        guard let authority, !target.isClaudeSession, !isGoalFreeRole(target.id),
              let commands = sessionCommands, let thread = target.threadID,
              let goal = try await commands.readThreadGoal(accountID: target.accountID, threadID: thread),
              goal.createdAt == note.targetGoalCreatedAt, goal.state == .blocked,
              try await validateExternalNote(note, request: receipt.request, target: target) == authority else {
            throw CockpitExternalNoteAdmission.rejected("OWNER_HANDBACK_ORIGINAL_GOAL_UNAVAILABLE")
        }
        let request = try Self.ownerHandbackResumeRequest(
            receipt, note: note, target: target, authority: authority, goal: goal,
        )
        let inbox = SessionReopenInbox(inbox: .standard, resumesGoal: true)
        _ = try await Task.detached(priority: .utility) { try inbox.submit(request) }.value
    }

    static func ownerHandbackResumeRequest(
        _ receipt: OrchestratorMessageReceipt, note: ExternalSessionNote,
        target: WorkspaceSession, authority: String, goal: CodexThreadGoalSnapshot,
    ) throws -> SessionReopenRequest {
        guard note.resumeOriginalGoal == true, receipt.request.caller.isManaged,
              try ExternalSessionNote.decode(receipt.request) == note,
              note.targetSessionID == target.id.rawValue.uuidString.lowercased(),
              note.targetThreadID == target.threadID,
              note.delegationID != nil, let created = goal.createdAt,
              created == note.targetGoalCreatedAt, goal.state == .blocked else {
            throw NativeControlError("OWNER_HANDBACK_ORIGINAL_GOAL_UNAVAILABLE")
        }
        return try SessionReopenRequest(
            id: receipt.request.id, sessionID: target.id.rawValue.uuidString,
            accountID: target.accountID.rawValue.uuidString, expectedThreadID: target.threadID,
            expectedWorkingDirectory: target.path, caller: receipt.request.caller, delegationID: note.delegationID,
            origin: .app,
        ).resumingGoal(
            createdAt: created,
            objectiveSHA256: SHA256.hash(data: Data(goal.objective.utf8)).map { String(format: "%02x", $0) }.joined(),
        ).bindingOwnerHandback(.init(
            noteID: receipt.request.id, noteAcceptedAt: receipt.acceptedAt,
            payloadDigest: nativeInstructionPayloadDigest(
                payloadIdentity: externalNoteIdentity(receipt.request, target: target, authority: authority),
                text: externalNoteText(note, request: receipt.request, target: target),
            ), authority: authority, historyAccountID: target.effectiveHistoryAccountID,
            originalTokenBudget: goal.tokenBudget,
        ))
    }

    /// Renew the original managed authority and durable receipt at each native-effect boundary.
    /// Note text is never interpreted as an action, and ordinary information cannot reach this path.
    func authorizeOwnerHandbackResume(_ request: SessionReopenRequest, target: WorkspaceSession) async throws {
        guard let handback = request.ownerHandback else { return }
        _ = try request.bindingOwnerHandback(handback)
        let store = OrchestratorMessageInbox(inbox: .standard)
        guard let receipt = try await Task.detached(priority: .utility, operation: {
            try store.receipt(id: handback.noteID)
        }).value, receipt.request.caller == request.caller, receipt.acceptedAt == handback.noteAcceptedAt,
            let note = try? ExternalSessionNote.decode(receipt.request), note.resumeOriginalGoal == true,
            note.delegationID == request.delegationID, note.targetGoalCreatedAt == request.resumeGoalCreatedAt,
            note.targetSessionID == request.sessionID, note.targetThreadID == request.expectedThreadID,
            target.effectiveHistoryAccountID == handback.historyAccountID else {
            throw NativeControlError("OWNER_HANDBACK_BINDING_CHANGED")
        }
        guard receipt.phase == .delivered else {
            if [.queued, .sending].contains(receipt.phase) {
                throw OwnerHandbackResumeWait(reason: "original note delivery pending")
            }
            throw NativeControlError("OWNER_HANDBACK_DELIVERY_UNCONFIRMED: no replay")
        }
        let authority = try await validateExternalNote(note, request: receipt.request, target: target)
        // A handback stored by an earlier build keeps its text without the TC#286 marking.
        guard let authority, let native = try await NativeInstructionJournal.shared
            .lookup("external-note:" + handback.noteID)?.receipt,
            Self.ownerHandbackNativeReceiptMatches(
                native, receipt: receipt, handback: handback, target: target,
            ), Self.externalNoteTexts(note, request: receipt.request, target: target, stored: nil).contains(where: {
                handback.payloadDigest == Self.nativeInstructionPayloadDigest(
                    payloadIdentity: Self.externalNoteIdentity(receipt.request, target: target, authority: authority),
                    text: $0,
                )
            }) else { throw NativeControlError("OWNER_HANDBACK_NATIVE_BINDING_CHANGED") }
        try authorizeSessionReopen(request, target: target)
    }

    static func ownerHandbackNativeReceiptMatches(
        _ native: NativeInstructionReceipt, receipt: OrchestratorMessageReceipt,
        handback: OwnerHandbackGoalResume, target: WorkspaceSession,
    ) -> Bool {
        receipt.phase == .delivered
            && receipt.targetAccountID?.lowercased() == target.accountID.rawValue.uuidString.lowercased()
            && receipt.targetThreadID == target.threadID && native.intentID == "external-note:" + handback.noteID
            && native.authorizationID == handback.noteID && native.authorizationScope == "external-note"
            && native.revision > 0 && [.accepted, .resultSubmitted, .verified].contains(native.phase)
            && native.nativeTurnID?.isEmpty == false && native.nativeTurnID == receipt.nativeChatID
            && native.payloadDigest == handback.payloadDigest && native.target.sessionID == target.id
            && native.target.projectID == target.projectID && native.target.accountID == target.accountID
            && native.target.threadID == target.threadID && native.target.engineIdentifier == "codex"
    }

    static func ownerHandbackWaitReason(_ error: Error) -> String? {
        if let wait = error as? OwnerHandbackResumeWait {
            return wait.localizedDescription
        }
        if case SessionCommandError.workReserveReached = error {
            return "OWNER_HANDBACK_WAIT: account reserve held"
        }
        if error is CockpitTypingBusy {
            return "OWNER_HANDBACK_WAIT: typing lock busy"
        }
        let failure = (error as? SessionGoalResumeInputFailure) ?? (error as? SessionGoalResumeUnsent)?.reason
        switch failure {
        case .surfaceNotReady, .nativeIdleUnavailable, .recentTyping, .queuedInput, .questionPending,
             .dialogOpen, .instructionPending, .composerNotEmpty, .nativeTurnActive, .manualInputChanged:
            return "OWNER_HANDBACK_WAIT: " + (failure?.rawValue ?? "input unavailable")
        default: return nil
        }
    }
}
