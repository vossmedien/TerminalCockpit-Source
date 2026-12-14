import CompanionAPI
import CoreDomain
import Foundation

extension CockpitRootView {
    /// The new wire opcodes fail closed on legacy hosts. Root supplies the existing fresh F/B source.
    func executeBoundCompanionSession(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
        currentBinding: @escaping @MainActor @Sendable () async -> CompanionSessionBinding?,
    ) async -> CompanionCommandResult.Reason? {
        guard command.action.bindingAction == command.action, let original = command.targetBinding,
              command.commandID == execution.permit.authentication.requestID,
              let session = workspaceSessions.first(where: {
                  $0.id.rawValue == original.sessionID && $0.projectID.rawValue == original.projectID
                      && $0.accountID.rawValue == original.accountID
                      && $0.effectiveHistoryAccountID.rawValue == original.historyAccountID
                      && $0.threadID == original.threadID
              }), projectController.listedProjects.contains(where: {
                  $0.id == session.projectID && $0.canonicalPath == original.projectPath
              }), await currentBinding().map({ original.matches($0) }) == true else { return .targetGone }
        let bound = execution.targeting(
            session,
            validateNativeBinding: {
                guard await currentBinding().map({ original.matches($0) }) == true else {
                    throw CompanionEnvelopeFailure.invalidIdentity
                }
            },
        )
        guard bound.isCurrent else { return .notPermitted }
        switch command.action {
        case .pauseBoundSession: return await pauseFromCompanion(session, execution: bound)
        case .resumeBoundSession: return await resumeFromCompanion(session, execution: bound)
        case .instructBoundSession:
            guard command.imageData != nil || command.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty == false else { return .malformed }
            guard let text = await companionTextWithImage(command, execution: bound) else { return .failed }
            return await instructFromCompanion(session, text: text, commandID: command.commandID, execution: bound)
        default: return .notPermitted
        }
    }
}
