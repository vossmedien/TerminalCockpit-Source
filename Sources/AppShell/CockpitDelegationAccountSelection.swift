import CoreDomain
import Foundation

enum CockpitDelegationAccountSelection {
    /// The candidates the start admission ranks, and the binding that still holds: a binding whose own
    /// refusal releases it (`CockpitAutomaticAccountSelection.releases`) no longer narrows the candidates.
    /// A /usage older than 300 s keeps it bound, so that wait stands instead of a start on another account.
    static func admissionCandidates<Account>(
        _ accounts: [Account], id: (Account) -> AccountID, binding: AccountID?, refusal: (AccountID) -> String?,
    ) -> (binding: AccountID?, candidates: [Account]) {
        let held = binding.flatMap { bound in
            refusal(bound).map { CockpitAutomaticAccountSelection.releases(reserved: false, quotaRefusal: $0) }
                == true ? nil : bound
        }
        if let binding, held == nil {
            let line = "account binding \(binding.rawValue.uuidString) refused for this start; balancer chooses"
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        }
        return (held, accounts.filter { CockpitAutomaticAccountSelection.permits(id($0), boundTo: held) })
    }
}
