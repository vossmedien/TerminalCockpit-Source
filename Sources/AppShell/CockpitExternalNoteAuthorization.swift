import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    func externalNoteAuthorization(
        _ native: NativeInstructionReceipt, store: OrchestratorMessageInbox,
    ) async -> NativeInstructionReadiness {
        guard let id = native.authorizationID else { return .reject("Die Peer-Herkunft ist nicht bestätigt.") }
        do {
            guard let record = try await NativeInstructionJournal.shared.lookup(native.intentID),
                  record.senderIdentifier == SessionInputSender.peer.rawValue else {
                return .reject("Die Peer-Herkunft ist nicht bestätigt.")
            }
            let current = try await Task.detached(priority: .utility) { try store.receipt(id: id) }.value
            guard let receipt = current, receipt.phase == .sending else {
                return .reject("Die Notizfreigabe fehlt oder ist abgelaufen.")
            }
            let note = try currentExternalNote(receipt)
            let originalTarget = try externalNoteTarget(note, receipt: receipt)
            let authority = try await validateExternalNote(
                note, request: receipt.request, target: originalTarget,
            )
            guard let target = externalNoteSession(note, caller: receipt.request.caller),
                  SessionGoalBinding(originalTarget).matches(target),
                  originalTarget.effectiveHistoryAccountID == target.effectiveHistoryAccountID,
                  native.target.sessionID == target.id,
                  native.target.projectID == target.projectID,
                  native.target.accountID == target.accountID,
                  native.target.threadID == target.threadID,
                  Self.externalNoteBindingMatches(
                      note, request: receipt.request, target: target, authority: authority,
                      digest: native.payloadDigest, stored: record.text,
                  ) else {
                return .reject("NOTE_PAYLOAD_BINDING_CHANGED: Die gespeicherte Notiz passt nicht mehr zur Zielbindung.")
            }
            try await authorizeAutoParkNote(receipt, note: note, target: target, native: native)
            try requireExternalNoteAllowed(target)
            return .ready
        } catch {
            switch CockpitExternalNoteAdmission.classify(error) {
            case let .waiting(reason): return .wait(reason)
            case let .rejected(reason): return .reject(reason)
            }
        }
    }

    private func currentExternalNote(_ receipt: OrchestratorMessageReceipt) throws -> ExternalSessionNote {
        let note = try ExternalSessionNote.decode(receipt.request)
        guard !Self.externalNoteDeliveryExpired(note, acceptedAt: receipt.acceptedAt) else {
            throw CockpitExternalNoteAdmission.rejected("Die Notizfreigabe fehlt oder ist abgelaufen.")
        }
        return note
    }
}
