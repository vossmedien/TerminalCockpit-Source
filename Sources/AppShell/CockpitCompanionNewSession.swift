import CompanionAPI
import CoreDomain
import Foundation

extension CockpitRootView {
    /// The phone's original command ID is also the one permitted native launch intent.
    func newSessionFromCompanion(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard execution.isCurrent, execution.target == nil, execution.requiredLevel >= .steer,
              command.newSessionRequestID == command.commandID,
              let target = command.newSessionProject, let provider = command.newSessionProvider,
              let project = projectController.listedProjects.first(where: { $0.id.rawValue == target.id }),
              project.kind != .chats, project.canonicalPath == target.path,
              projectController.isReachable(project) else { return .targetGone }
        let accountID = command.newSessionAccountID.map(AccountID.init(rawValue:))
        if let selectedAccountID = command.newSessionAccountID,
           !companionNewSessionAccounts.contains(where: {
               $0.id == selectedAccountID && $0.provider == provider
           }) {
            return .targetGone
        }
        do {
            let receipt = try await admitNewSessionTask(
                command.text ?? "", projectID: project.id, provider: provider,
                accountID: accountID,
                requestID: command.commandID, execution: execution,
            )
            explain(command.commandID, receipt)
            return nil
        } catch {
            explain(command.commandID, error.localizedDescription)
            return .failed
        }
    }
}
