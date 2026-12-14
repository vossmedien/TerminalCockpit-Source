import CoreDomain
import Foundation

public extension SessionCommandCoordinator {
    func switchPermissions(
        _ reference: ProjectSessionReference,
        to permissions: SessionPermissionConfiguration,
        turnPolicy: SessionHandoffTurnPolicy,
        waitTimeout: Duration = .seconds(300),
    ) async throws -> CodexSessionLaunch {
        let commander = try await threadCommander(accountID: reference.account.id, threadID: reference.threadID)
        try await settleSourceTurn(
            threadID: reference.threadID,
            commander: commander,
            policy: turnPolicy,
            timeout: waitTimeout,
        )
        return try await launch(
            threadID: reference.threadID,
            title: reference.title,
            model: reference.model,
            reasoningEffort: reference.reasoning,
            permissions: permissions,
            memory: reference.memory,
            workingDirectory: URL(fileURLWithPath: reference.workingDirectory, isDirectory: true),
            commander: commander,
        )
    }
}
