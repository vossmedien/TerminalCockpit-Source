import CoreDomain
import Foundation
import ModelFeature
import Observation

@MainActor
@Observable
final class ModelCatalogController {
    private let manager: (any ModelRuntimeManaging)?
    private var states: [AccountID: ModelCatalogState] = [:]
    private var loads: [AccountID: Task<Void, Never>] = [:]

    init(manager: (any ModelRuntimeManaging)?) {
        self.manager = manager
    }

    var loadingAccounts: Set<AccountID> {
        Set(loads.keys)
    }

    func state(for accountID: AccountID) -> ModelCatalogState? {
        states[accountID]
    }

    /// A caller arriving while the account loads waits for that load instead of reading nothing.
    func load(accountID: AccountID, forceRefresh: Bool = false) async {
        guard let manager else {
            states[accountID] = .unavailable(String(localized: "Der Modellkatalog ist nicht verfügbar.", bundle: .main))
            return
        }
        if let running = loads[accountID] {
            await running.value
            return
        }
        let load = Task {
            states[accountID] = await manager.modelCatalog(accountID: accountID, forceRefresh: forceRefresh)
        }
        loads[accountID] = load
        await load.value
        loads[accountID] = nil
    }
}
