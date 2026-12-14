import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Reads the stored message, never treating an in-memory entry as durable evidence.
    func persistedWorkerReport(id: UUID) async throws -> OrchestrationChatMessage? {
        guard didLoad else { throw OrchestrationError.stale }
        let stored = try await persistence.loadOrchestration()
        guard didLoad else { throw OrchestrationError.stale }
        return try workerReport(id: id, in: stored.chat ?? [])
    }

    var pendingWorkerReportAcknowledgements: [OrchestrationChatMessage] {
        chatMessages.filter { $0.workerReportAwaitingAcknowledgement == true }
    }

    /// Persists external information before scheduling an assessment. The caller binds the
    /// message ID to the report basename and the digest to its unchanged original bytes.
    /// Pending files pin their receipt in the existing history. Intake pauses at 60 pins;
    /// ordinary history remains bounded independently and no accepted receipt is evicted.
    func noteWorkerReportDurably(
        id: UUID, text: String, originSessionID: SessionID?, fileDigest: String, fileName: String,
        sessionIDs: [SessionID?],
    ) async throws {
        guard text.count <= OrchestrationChatMessage.maximumTextLength, !fileDigest.isEmpty,
              validReportFileName(fileName) else {
            throw OrchestrationError.invalidAssessment
        }
        let stored = try await persistedWorkerReport(id: id)
        let inMemory = try workerReport(id: id, in: state.chat ?? [])
        for message in [stored, inMemory].compactMap(\.self) {
            try validateWorkerReport(
                message, text: text, originSessionID: originSessionID, fileDigest: fileDigest, fileName: fileName,
            )
        }
        if stored == nil {
            if inMemory == nil {
                guard pendingWorkerReportAcknowledgements.count < OrchestrationChatMessage.maximumStoredMessages
                else { throw OrchestrationError.stale }
                appendChat(.init(
                    id: id, role: .coordinator, text: text, originSessionID: originSessionID,
                    provenance: .externalAgentInformation, workerReportFileDigest: fileDigest,
                    workerReportFileName: fileName, workerReportAwaitingAcknowledgement: true,
                ), inferReplyTo: false)
            }
            try await persist()
            guard let confirmed = try await persistedWorkerReport(id: id) else {
                throw OrchestrationError.stale
            }
            try validateWorkerReport(
                confirmed, text: text, originSessionID: originSessionID, fileDigest: fileDigest, fileName: fileName,
            )
            enqueueInformationAssessment(sessionIDs: sessionIDs)
        }
    }

    /// The synchronous callback rechecks the exact file/binding after the durable read, then
    /// removes those bytes or proves that immutable basename absent. Errors leave the pin intact.
    func acknowledgeWorkerReport(
        id: UUID, fileDigest: String, fileName: String, acknowledge: () throws -> Void,
    ) async throws {
        guard validReportFileName(fileName), let stored = try await persistedWorkerReport(id: id) else {
            throw OrchestrationError.stale
        }
        try validateWorkerReport(
            stored, text: stored.text, originSessionID: stored.originSessionID,
            fileDigest: fileDigest, fileName: fileName,
        )
        if let current = try workerReport(id: id, in: chatMessages) {
            try validateWorkerReport(
                current, text: stored.text, originSessionID: stored.originSessionID,
                fileDigest: fileDigest, fileName: fileName,
            )
        }
        try acknowledge()
        guard let index = state.chat?.firstIndex(where: { $0.id == id }),
              state.chat?[index].workerReportAwaitingAcknowledgement == true else { return }
        state.chat?[index].workerReportAwaitingAcknowledgement = false
        state.chat = retainedChatHistory(chatMessages)
        try await persist()
    }
}

private extension OrchestrationController {
    func workerReport(id: UUID, in messages: [OrchestrationChatMessage]) throws -> OrchestrationChatMessage? {
        let matches = messages.filter { $0.id == id }
        guard matches.count <= 1 else { throw OrchestrationError.stale }
        return matches.first
    }

    func validateWorkerReport(
        _ message: OrchestrationChatMessage, text: String, originSessionID: SessionID?, fileDigest: String,
        fileName: String,
    ) throws {
        guard message.role == .coordinator, message.text == text, message.originSessionID == originSessionID,
              message.provenance == .externalAgentInformation, message.workerReportFileDigest == fileDigest,
              message.inReplyTo == nil, message.nativeReplyBinding == nil,
              message.workerReportFileName.map({ $0 == fileName }) ?? true else {
            throw OrchestrationError.stale
        }
    }

    func validReportFileName(_ name: String) -> Bool {
        name.hasPrefix("report-") && name.hasSuffix(".json") && name.utf8.count <= 255
            && !name.contains("/") && !name.contains("\0")
    }
}
