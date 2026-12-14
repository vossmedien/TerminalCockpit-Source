import CoreDomain
import Foundation

public extension SessionCommandCoordinator {
    func orchestrationMemoryConfiguration(for memory: MemoryPackConfiguration) throws -> Data {
        try memoryConfigurator.backendConfigurationData(for: memory)
    }

    /// App-server overrides that give every session of the account the coordinator tools and Codex's
    /// plan tool, also a remote session whose thread runs in the account's own app-server.
    func cockpitToolArguments(accountID: AccountID) -> [String] {
        memoryConfigurator.delegationArguments(accountID: accountID.rawValue.uuidString)
            + SessionTaskList.codexToolArguments
    }
}
