import CoreDomain
import Foundation

/// A project, parent or coordinator account is intent, not a named account (user decision 26.10.2026): when
/// it cannot take the work, another account of the provider does. `automaticWorkerAccount` released such a
/// binding on the user's general minimum only, while the start admission applies the task class's minimum;
/// a lead at 14 % kept its own account bound and a demanding delegation was declined at 20 % instead of
/// starting elsewhere (projectx ce3d5803, 19.11.2026). A named `account` never reaches this path.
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
