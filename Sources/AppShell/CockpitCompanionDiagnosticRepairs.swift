import CompanionAPI
import Foundation

extension CockpitCompanionDiagnostics {
    /// A historical result stays visible for the same original identity, even after its old
    /// presentation lease expired. It cannot grant another repair or authorize native work.
    static func mergingRepairs(
        _ repairs: [CompanionDiagnosticSnapshot], into findings: [CompanionDiagnosticSnapshot],
        current: CompanionSessionBinding, now: Date,
    ) -> [CompanionDiagnosticSnapshot] {
        guard current.isCurrent(now: now) else { return findings }
        return repairs.reduce(into: findings) { result, repair in
            let original = repair.target
            guard original.isValid, original.projectID == current.projectID,
                  original.projectPath == current.projectPath,
                  original.sessionID == current.sessionID, original.accountID == current.accountID,
                  original.historyAccountID == current.historyAccountID, original.threadID == current.threadID,
                  original.frontendGeneration == current.frontendGeneration,
                  original.backendGeneration == current.backendGeneration, original.revision == current.revision,
                  original.leadBindingID == current.leadBindingID else { return }
            if let index = result.firstIndex(where: { $0.id == repair.id }) {
                result[index].repairRequestID = repair.repairRequestID
                result[index].rereadAt = repair.rereadAt
                result[index].rereadResult = repair.rereadResult
                result[index].repairCapability = nil
            } else {
                result.append(repair)
            }
        }
    }
}
