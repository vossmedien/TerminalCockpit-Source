import CompanionAPI
import CoreDomain
import CryptoKit
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    func enqueueCompanionChatMessage(
        _ action: OrchestratorAction, index: Int, context: ActionContext, execution: CockpitCompanionExecution,
    ) async throws -> NativeInstructionReceipt {
        try execution.require()
        guard let requestID = execution.permit.authentication.requestID else {
            throw NativeControlError("Nachricht oder gebundene Anfrage-ID fehlt.")
        }
        let text = try Self.companionChatInput(action)
        let target = try requireSession(action.session, origin: context.origin)
        try requireRouting(to: target, origin: context.origin, userDirected: true, request: context.request)
        let bound = companionChatTargetExecution(target, execution: execution)
        let intentID = Self.companionChatInstructionID(requestID: requestID, index: index).uuidString
        configureCompanionInstructionAuthorization()
        // Resolve an old intent before reopening a closed tile. No replay of an unclear send.
        if let old = try await NativeInstructionJournal.shared.lookup(intentID) {
            try bound.require()
            guard old.text == text, old.receipt.target.sessionID == target.id,
                  old.receipt.target.accountID == target.accountID,
                  old.receipt.target.projectID == target.projectID,
                  old.receipt.target.threadID == target.threadID,
                  old.receipt.authorizationID == intentID,
                  old.receipt.authorizationScope == CockpitCompanionQueuedInstructions.directScope else {
                throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
            }
            return old.receipt
        }
        try await validateCompanionGoalRequest(action, target: target, execution: bound)
        let prepared = await prepareCompanionInstructionSession(target, execution: bound)
        guard case let .ready(current) = prepared else {
            throw NativeControlError("Die Zielsession konnte nicht für die Nachricht vorbereitet werden.")
        }
        try bound.require()
        try CockpitCompanionExecutionRegistry.bind(bound, to: intentID)
        let receipt = await enqueueNativeInstruction(
            intentID: intentID, payloadIdentity: CockpitCompanionQueuedInstructions.directScope,
            text: text, into: current, authorizationID: intentID,
            authorizationScope: CockpitCompanionQueuedInstructions.directScope,
        )
        if receipt.phase == .waiting {
            deliverQueuedInputs(explicitTarget: current.id)
        }
        return receipt
    }

    func companionChatTargetExecution(
        _ target: WorkspaceSession, execution: CockpitCompanionExecution,
    ) -> CockpitCompanionExecution {
        execution.targeting(target, stillCurrent: {
            workspaceSessions.first(where: { $0.id == target.id })
                .map { Self.sameCompanionInstructionBinding(target, $0) } == true
        })
    }

    static func companionChatInstructionID(requestID: UUID, index: Int) -> UUID {
        // Text is not part of identity: a changed body in the same action slot must conflict.
        let key = "cockpit-companion-chat-message/v1|\(requestID.uuidString)|\(index)"
        let bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        ))
    }

    static func companionChatMessageStatus(_ receipt: NativeInstructionReceipt) -> String {
        // Closed at the lead it left, but not refused: the hand-over names the actual recipient.
        if receipt.forwardedTo != nil {
            return receipt.detail ?? leadInputForwardedNeutral
        }
        return switch receipt.phase {
        case .waiting:
            String(localized: "Nachricht vorgemerkt; wartet auf freie Eingabe.", bundle: .main)
        case .sending, .submitted:
            String(localized: "Nachricht übergeben; native Annahme noch nicht bestätigt.", bundle: .main)
        case .accepted, .resultSubmitted, .verified:
            String(localized: "Nachricht nativ angenommen.", bundle: .main)
        case .unknown:
            String(localized: "Zustellung unklar; kein erneuter Versand.", bundle: .main)
        case .rejected, .failed:
            receipt.detail ?? String(localized: "Nachricht nicht zugestellt.", bundle: .main)
        }
    }
}
