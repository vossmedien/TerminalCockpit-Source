import CoreDomain
import Foundation

extension CockpitRootView {
    func recoverLegacyNativeInputs() {
        let links = CockpitWorkerLinks.shared
        for sessionID in links.inputs.keys {
            guard let entry = links.firstInput(for: sessionID), entry.legacyDeliveryUncertain,
                  !links.deliveringInputs.contains(sessionID),
                  Date().timeIntervalSince(links.lastInputAt[sessionID] ?? .distantPast) > 15,
                  let session = workspaceSessions.first(where: { $0.id == sessionID }) else { continue }
            links.deliveringInputs.insert(sessionID)
            Task {
                defer { links.deliveringInputs.remove(sessionID) }
                await recoverLegacyNativeInput(entry, session: session)
            }
        }
    }

    /// Unjournaled queues do not persist whether paste/Return had begun. Retain their receipt IDs,
    /// disclose uncertainty and never turn missing evidence into permission to resend.
    func recoverLegacyNativeInput(_ entry: CockpitQueuedInput, session: WorkspaceSession) async {
        guard entry.nativeIntentID == nil, entry.legacyDeliveryUncertain else { return }
        let old = CockpitInstructionReceipts.waitingReceiptIDs(for: entry.text, in: session.id)
        let target = NativeInstructionTarget(
            sessionID: session.id, projectID: session.projectID, accountID: session.accountID,
            threadID: nil, engineIdentifier: session.providerDescriptor.engineIdentifier,
            runtimeRevision: nil,
        )
        do {
            try await NativeInstructionJournal.shared.recoverPersistedTerminalInput(
                entry, target: target, previousReceiptIDs: old,
                queuedAt: CockpitInstructionReceipts.queuedAt(of: entry.id) ?? Date(),
            )
            CockpitInstructionReceipts.noteUnknown(entry.text, in: session.id)
            CockpitWorkerLinks.shared.acknowledgeInput(entry, for: session.id)
        } catch {
            // Hold the original entry while storage is unavailable. In particular, do not take
            // the old typing branch as a fallback after an unsuccessful journal import.
            CockpitWorkerLinks.shared.lastInputAt[session.id] = Date()
        }
    }
}

extension NativeInstructionJournal {
    /// Uses the original durable record and CAS; no terminal input, authority grant or native
    /// acceptance is produced. Keep the uncertainty in history instead of inferring a lost send.
    @discardableResult
    func retireLegacyThrottleNotice(_ record: NativeInstructionRecord) async throws -> Bool {
        guard record.canRetireLegacyThrottleNotice else { return false }
        try await transition(
            record.receipt.intentID, to: .rejected,
            detail: NativeInstructionRecord.retiredLegacyThrottleNoticeDetail,
            expectedReceipt: record.receipt,
        )
        return true
    }

    /// Keep the original queue ID for new imports and reuse an older import if recovery already
    /// journaled it. Claim validates the exact body, sender and target before the queue can advance.
    @discardableResult
    func recoverPersistedTerminalInput(
        _ entry: CockpitQueuedInput, target: NativeInstructionTarget,
        previousReceiptIDs: [UUID] = [], queuedAt: Date = Date(),
    ) async throws -> NativeInstructionRecord {
        guard entry.nativeIntentID == nil, entry.legacyDeliveryUncertain else { throw Self.conflict(
            at: #fileID,
            line: #line,
        ) }
        var id = entry.id
        for candidate in [entry.id] + previousReceiptIDs.filter({ $0 != entry.id })
            where try await lookup("legacy:" + candidate.uuidString) != nil {
            id = candidate
            break
        }
        var receipt = NativeInstructionReceipt(
            receiptID: id, intentID: "legacy:" + id.uuidString,
            payloadDigest: CockpitRootView.nativeInstructionPayloadDigest(
                payloadIdentity: "legacy-recovery", text: entry.text,
            ), target: target, queuedAt: queuedAt, updatedAt: max(Date(), queuedAt), phase: .unknown,
        )
        receipt.authorizationScope = "legacy-recovery"
        receipt.detail = "Alte Eingabe ohne native Ziel-/Versandbelege; keine automatische Wiederholung."
        return try await claim(.init(receipt: receipt, text: entry.text, senderIdentifier: entry.sender.rawValue))
    }
}
