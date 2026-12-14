import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

extension CockpitRootView {
    func enqueueNativeInstruction(
        intentID: String, payloadIdentity: String, text: String, into session: WorkspaceSession,
        authorizationID: String? = nil, authorizationScope: String = "scheduled",
        workDraft: NativeInstructionWorkDraft? = nil, sender: SessionInputSender = .user,
    ) async -> NativeInstructionReceipt {
        let receipt = await makeNativeInstructionReceipt(
            intentID: intentID, payloadIdentity: payloadIdentity, text: text, into: session,
            authorizationID: authorizationID, authorizationScope: authorizationScope,
        )
        return await enqueueNativeInstruction(receipt, text: text, workDraft: workDraft, sender: sender)
    }

    func makeNativeInstructionReceipt(
        intentID: String, payloadIdentity: String, text: String, into session: WorkspaceSession,
        authorizationID: String?, authorizationScope: String,
    ) async -> NativeInstructionReceipt {
        var receipt = await NativeInstructionReceipt(
            receiptID: UUID(uuidString: intentID) ?? UUID(), intentID: intentID,
            payloadDigest: Self.nativeInstructionPayloadDigest(payloadIdentity: payloadIdentity, text: text),
            target: nativeInstructionTarget(session), queuedAt: Date(), updatedAt: Date(), phase: .waiting,
        )
        receipt.authorizationID = authorizationID
        receipt.authorizationScope = authorizationID == nil ? nil : authorizationScope
        return receipt
    }

    func enqueueNativeInstruction(
        _ initial: NativeInstructionReceipt, text: String, workDraft: NativeInstructionWorkDraft? = nil,
        sender: SessionInputSender,
    ) async -> NativeInstructionReceipt {
        var receipt = initial
        let intentID = receipt.intentID
        do {
            if let stored = try await NativeInstructionJournal.shared.lookup(intentID) {
                guard Self
                    .sameNativeIntent(stored, proposed: receipt, text: text, workDraft: workDraft, sender: sender)
                else {
                    receipt.phase = .rejected
                    receipt.detail = "Die Versand-ID gehört bereits zu einer anderen Eingabe oder Zielsession."
                    return receipt
                }
                return stored.receipt
            }
            if text.isEmpty || text.utf8.count > NativeInstructionRecord.maximumTextBytes
                || intentID.isEmpty || intentID.utf8.count > NativeInstructionRecord.maximumIntentIDBytes {
                receipt.phase = .rejected
                receipt.detail = "Die Eingabe oder Versand-ID liegt außerhalb der zulässigen Größe."
                return receipt
            }
            if let refusal = enqueueRefusal(receipt) {
                receipt.phase = .rejected
                receipt.detail = refusal
                return receipt
            }
            let record = try await NativeInstructionJournal.shared.claim(.init(
                receipt: receipt, text: text, senderIdentifier: sender.rawValue,
                workDraft: workDraft,
            ))
            CockpitWorkerLinks.shared.queueNativeInstruction(record)
            return record.receipt
        } catch {
            receipt.phase = .unknown
            receipt.detail = "Die dauerhafte Versandabsicht konnte nicht bestätigt werden; keine Eingabe begonnen."
            return receipt
        }
    }

    /// A stop means nothing runs by itself afterwards, so nothing is held for that moment.
    private func enqueueRefusal(_ receipt: NativeInstructionReceipt) -> String? {
        guard let session = windowRegistry.hotSession(for: receipt.target.sessionID),
              Self.matchesNativeSession(receipt, actual: session),
              receipt.projectLead != nil ? validProjectLeadInstruction(receipt)
              : receipt.target.runtimeRevision != nil else {
            return "Die Zielsession wurde geändert oder ist nicht verbunden. Die Nachricht wurde nicht gesendet."
        }
        return scopeStopped(session) ? "Das Projekt oder die Session ist angehalten. Die Nachricht wurde nicht "
            + "gesendet; sende sie nach dem Fortsetzen erneut." : nil
    }

    private static func sameNativeIntent(
        _ stored: NativeInstructionRecord, proposed: NativeInstructionReceipt, text: String,
        workDraft: NativeInstructionWorkDraft?, sender: SessionInputSender,
    ) -> Bool {
        let original = stored.receipt
        return original.payloadDigest == proposed.payloadDigest && stored.text == text && stored.workDraft == workDraft
            && stored.senderIdentifier == sender.rawValue
            && original.authorizationID == proposed.authorizationID
            && original.authorizationScope == proposed.authorizationScope
            && original.workerReportAuthority == proposed.workerReportAuthority
            && original.goalRequest == proposed.goalRequest
            && original.projectLead == proposed.projectLead
            && original.target.sessionID == proposed.target.sessionID
            && original.target.projectID == proposed.target.projectID
            && original.target.accountID == proposed.target.accountID
            && original.target.engineIdentifier == proposed.target.engineIdentifier
            && (original.target.threadID == nil || original.target.threadID == proposed.target.threadID)
    }
}
