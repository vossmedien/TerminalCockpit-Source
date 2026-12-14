import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature

extension CockpitRootView {
    func configureNativeSessionNoteAuthorization() {
        // The inbox may already have expired a note while its waiting journal entry survived.
        // Rebind on startup even with an empty inbox so that entry can settle without a resend.
        configureNativeInstructionAuthorization(namespace: "session-note") { receipt in
            await nativeSessionNoteReadiness(receipt)
        }
    }

    /// A verified same-project note can use the existing native peer lane. The durable note file
    /// remains until native acceptance, so an active Goal cannot starve a Lead handback at the TUI.
    func nativeSessionNoteRoute(
        _ note: SessionNoteDesk.Pending, target: WorkspaceSession,
    ) async -> SessionNoteRouter.Route? {
        guard let original = note.receipt else { return nil }
        let intent = "session-note:" + note.id
        // Journal authorizations are process-local; recovered receipts still need this callback.
        configureNativeSessionNoteAuthorization()
        // A recorded native attempt owns this note even while the retained target is reconnecting.
        // Falling back to terminal typing here could deliver the same note twice after a restart.
        do {
            if let stored = try await NativeInstructionJournal.shared.lookup(intent) {
                guard Self.nativeSessionNoteRecordMatches(original, record: stored) else { return .later }
                return Self.nativeSessionNoteOutcome(stored.receipt.phase)
            }
        } catch { return .later }
        guard !target.isClaudeSession,
              let context = orchestration?.currentContext(forSession: target.id),
              !context.usesTerminalInput, context.identity.threadID == target.threadID,
              note.admitted.target.id == target.id.rawValue.uuidString
        else { return nil }
        let receipt = await enqueueNativeInstruction(
            intentID: intent, payloadIdentity: original.data.base64EncodedString(),
            text: note.message, into: target, authorizationID: note.id,
            authorizationScope: "session-note", sender: .peer,
        )
        return Self.nativeSessionNoteOutcome(receipt.phase)
    }

    /// The original bytes bind sender and target; a reused ID never borrows another note's effect.
    static func nativeSessionNoteRecordMatches(
        _ original: PendingSessionNote, record: NativeInstructionRecord,
    ) -> Bool {
        let receipt = record.receipt
        return receipt.intentID == "session-note:" + original.request.id
            && receipt.authorizationScope == "session-note" && receipt.authorizationID == original.request.id
            && receipt.target.sessionID.rawValue.uuidString == original.request.targetID
            && record.senderIdentifier == SessionInputSender.peer.rawValue
            && receipt.payloadDigest == nativeInstructionPayloadDigest(
                payloadIdentity: original.data.base64EncodedString(), text: record.text,
            )
    }

    /// Existing native attempts own their queue slot, including unknown/waiting effects. Only a
    /// terminal receipt consumes the unchanged file; a repeat never charges the sender again.
    static func reconcileNativeSessionNote(
        _ original: PendingSessionNote, record: NativeInstructionRecord?, inbox: DelegationInbox,
        desk: inout SessionNoteDesk,
    ) throws -> Bool {
        guard let record else { return false }
        guard nativeSessionNoteRecordMatches(original, record: record) else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        switch record.receipt.phase {
        case .accepted, .resultSubmitted, .verified, .rejected, .failed:
            try inbox.acknowledgeNote(original)
        case .waiting, .sending, .submitted, .unknown:
            break
        }
        desk.finish(original.request.id, receipt: original)
        return true
    }

    /// A note waiting from an earlier build keeps its pre-fence text (`legacyMessage`) or its text without
    /// the TC#286 marking (`marked: false`) and is still delivered.
    static func nativeSessionNoteTextMatches(_ text: String, admitted: SessionNoteRules.Admitted) -> Bool {
        CockpitRelayFence.storedIDs(in: text).contains { id in
            text == SessionNoteRules.message(admitted, fenceID: id)
                || text == SessionNoteRules.message(admitted, fenceID: id, marked: false)
        } || text == SessionNoteRules.legacyMessage(admitted)
    }

    static func nativeSessionNoteOutcome(_ phase: NativeInstructionReceipt.Phase) -> SessionNoteRouter.Route {
        switch phase {
        case .accepted, .resultSubmitted, .verified: .native
        case .failed, .rejected: .relayed(.unconfirmed)
        case .waiting, .sending, .submitted, .unknown: .later
        }
    }

    private func nativeSessionNoteReadiness(_ receipt: NativeInstructionReceipt) async -> NativeInstructionReadiness {
        guard receipt.authorizationScope == "session-note", let id = receipt.authorizationID,
              receipt.intentID == "session-note:" + id,
              let original = await Task.detached(priority: .utility, operation: {
                  DelegationInbox.standard.pendingNotes().first { $0.request.id == id }
              }).value,
              let record = NativeInstructionJournal.shared.records[receipt.intentID],
              record.receipt.payloadDigest == receipt.payloadDigest,
              record.receipt.target == receipt.target
        else { return .reject("Die ursprüngliche Peer-Notiz ist nicht mehr gebunden.") }
        let checked = SessionNoteRules.check(original.request, among: sessionInsightEntries())
        guard case let .success(admitted) = checked.result,
              admitted.sender.id == original.request.senderID,
              admitted.target.id == original.request.targetID,
              Self.nativeSessionNoteTextMatches(record.text, admitted: admitted)
        else { return .reject("Die Peer-Quelle oder das Ziel ist nicht mehr gebunden.") }
        let expected = Self.nativeInstructionPayloadDigest(
            payloadIdentity: original.data.base64EncodedString(), text: record.text,
        )
        guard receipt.payloadDigest == expected else {
            return .reject("Die Peer-Notiz hat sich nach der Aufnahme geändert.")
        }
        guard let target = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
              target.id.rawValue.uuidString == original.request.targetID,
              !target.isClaudeSession,
              orchestration?.currentContext(forSession: target.id)?.identity.threadID == target.threadID
        else { return .wait("Die native Zielsession ist noch nicht verbunden.") }
        do {
            try requireExternalNoteAllowed(target, allowManagedChat: true)
        } catch {
            switch CockpitExternalNoteAdmission.classify(error) {
            case let .waiting(reason): return .wait(reason)
            case let .rejected(reason): return .reject(reason)
            }
        }
        return .ready
    }
}
