import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    func requireGlobalLeadHandbackIntake(
        _ pending: PendingDelegationReport, id: UUID, worker: WorkspaceSession,
    ) async throws {
        guard id == Self.globalWorkerReportMessageID(pending.id),
              let stored = try await orchestration?.persistedWorkerReport(id: id),
              stored.originSessionID == worker.id, stored.provenance == .externalAgentInformation,
              stored.workerReportFileName == pending.id,
              stored.workerReportFileDigest == Self.nativeInstructionPayloadDigest(
                  payloadIdentity: "worker-report-file/v1", text: pending.data.base64EncodedString(),
              ) else { throw LeadHandbackError.conflict }
    }

    func requireGlobalLeadHandbackSource(_ receipt: LeadHandbackReceipt) async throws {
        let id = Self.globalWorkerReportMessageID(receipt.reportFile)
        let anchor = "global-worker-report:" + id.uuidString + ":"
        guard receipt.sourceIntentID.hasPrefix(anchor), receipt.sourceIntentID.count == anchor.count + 64 else {
            throw LeadHandbackError.conflict
        }
        if let stored = try await orchestration?.persistedWorkerReport(id: id) {
            guard stored.originSessionID == receipt.origin.identity.sessionID,
                  stored.provenance == .externalAgentInformation,
                  stored.workerReportFileName == receipt.reportFile,
                  let digest = stored.workerReportFileDigest,
                  receipt.sourceIntentID == anchor + digest
            else { throw LeadHandbackError.conflict }
            return
        }
        // The bounded chat history may evict a released pin only after this exact native takeover.
        // That immutable instruction remains in the existing journal; it grants no parent/Goal rights.
        let intent = "lead-handback:review:\(receipt.reportDigest):\(receipt.reportedRevision)"
        guard let accepted = try await NativeInstructionJournal.shared.lookup(intent),
              accepted.receipt.authorizationScope == "lead-handback",
              accepted.receipt.authorizationID == receipt.reportDigest,
              accepted.receipt.target.sessionID == receipt.lead.identity.sessionID,
              accepted.receipt.target.accountID == receipt.lead.identity.accountID,
              accepted.receipt.target.threadID == receipt.lead.identity.threadID,
              accepted.receipt.nativeTurnID != nil,
              [.accepted, .resultSubmitted, .verified].contains(accepted.receipt.phase)
        else { throw LeadHandbackError.conflict }
    }
}
