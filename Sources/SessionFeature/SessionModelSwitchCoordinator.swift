import Foundation
import InstructionFeature

public struct SessionModelSelection: Equatable, Sendable {
    public let model: String
    public let reasoningEffort: String

    public init(model: String, reasoningEffort: String) {
        self.model = model
        self.reasoningEffort = reasoningEffort
    }
}

public extension SessionCommandCoordinator {
    func switchModel(
        _ reference: ProjectSessionReference,
        to selection: SessionModelSelection,
        turnPolicy: SessionHandoffTurnPolicy,
        waitTimeout: Duration = .seconds(300),
        authorize: (@Sendable () async throws -> Void)? = nil,
        retainedInstructions: InstructionSnapshot? = nil,
    ) async throws -> CodexSessionLaunch {
        guard authorize == nil || retainedInstructions != nil else { throw SessionCommandError.accountUnavailable }
        let commander = try await threadCommander(accountID: reference.account.id, threadID: reference.threadID)
        try await authorize?()
        try await settleSourceTurn(
            threadID: reference.threadID,
            commander: commander,
            policy: turnPolicy,
            timeout: waitTimeout, authorize: authorize,
        )
        try await authorize?()
        return try await launch(
            threadID: reference.threadID,
            title: reference.title,
            model: selection.model,
            reasoningEffort: selection.reasoningEffort,
            permissions: reference.permissions,
            memory: reference.memory,
            workingDirectory: URL(fileURLWithPath: reference.workingDirectory, isDirectory: true),
            commander: commander,
            retainedInstructions: retainedInstructions,
        )
    }
}
