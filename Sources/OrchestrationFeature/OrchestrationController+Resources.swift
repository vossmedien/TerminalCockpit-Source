import CoreDomain
import Foundation

public extension OrchestrationController {
    func existingCoordinatorSourceBinding(accountID: AccountID, threadID: String) async
        -> OrchestrationCoordinatorSourceBinding? {
        guard let reader = runtime as? any OrchestrationProcessResourceReading else { return nil }
        return await reader.existingCoordinatorSourceBinding(accountID: accountID, threadID: threadID)
    }

    /// This optional port only inspects runtimes already owned by this controller.
    func existingProcessBindings() async -> OrchestrationProcessBindings {
        guard let reader = runtime as? any OrchestrationProcessResourceReading else {
            return .init(sourceAvailable: false)
        }
        return await reader.existingProcessBindings()
    }
}
