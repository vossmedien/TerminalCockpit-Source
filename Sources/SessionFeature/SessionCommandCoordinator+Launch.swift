import CodexAPI
import CoreDomain
import Foundation
import InstructionFeature
import MemoryFeature

extension SessionCommandCoordinator {
    func launch(
        created: CodexCreatedSession,
        fallbackTitle: String,
        reasoningEffort: String? = nil,
        permissions: SessionPermissionConfiguration = .safeDefault,
        memory: MemoryPackConfiguration = .disabled,
        commander: any CodexSessionCommanding,
    ) async throws -> CodexSessionLaunch {
        try await launch(
            threadID: created.threadID,
            title: created.name ?? fallbackTitle,
            model: created.model,
            reasoningEffort: reasoningEffort,
            permissions: permissions,
            memory: memory,
            workingDirectory: created.workingDirectory,
            commander: commander,
            runtimeInstructionPaths: created.instructionSources,
        )
    }

    func launch(
        threadID: String?,
        title: String,
        model: String?,
        reasoningEffort: String? = nil,
        permissions: SessionPermissionConfiguration = .safeDefault,
        memory: MemoryPackConfiguration = .disabled,
        workingDirectory: URL,
        commander: any CodexSessionCommanding,
        runtimeInstructionPaths: [String]? = nil,
        retainedInstructions: InstructionSnapshot? = nil,
        materialization: CodexSessionMaterialization? = nil,
        lastActivityAt: Date? = nil,
    ) async throws -> CodexSessionLaunch {
        let instructions = await launchInstructionSnapshot(
            threadID: threadID, workingDirectory: workingDirectory, commander: commander,
            runtimePaths: runtimeInstructionPaths, retainedInstructions: retainedInstructions,
        )
        let arguments = try launchArguments(
            SessionLaunchArgumentOptions(
                threadID: threadID,
                workingDirectory: workingDirectory,
                model: model,
                reasoningEffort: reasoningEffort,
                permissions: permissions,
                memory: memory,
            ),
            commander: commander,
        )
        let plan = try await launchPlanner.makePlan(for: CodexLaunchRequest(
            workingDirectory: workingDirectory,
            arguments: arguments,
            environmentOverrides: commander.runtime.environment,
            scrollbackLines: 2000,
        ))
        return CodexSessionLaunch(
            threadID: threadID,
            account: commander.account,
            title: title,
            model: model,
            reasoningEffort: reasoningEffort,
            permissions: permissions,
            memory: memory,
            instructions: instructions,
            workingDirectory: workingDirectory,
            plan: plan,
            materialization: materialization,
            lastActivityAt: lastActivityAt,
        )
    }

    func referenceWorkingDirectory(_ reference: ProjectSessionReference) -> String {
        reference.workingDirectory
    }

    func settleSourceTurn(
        threadID: String,
        commander: any CodexSessionCommanding,
        policy: SessionHandoffTurnPolicy,
        timeout: Duration,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        try await authorize?()
        switch policy {
        case .interruptActiveTurn:
            if let authorize {
                _ = try await commander.interruptActiveTurn(threadID: threadID, authorize: authorize)
            } else {
                _ = try await commander.interruptActiveTurn(threadID: threadID)
            }
            try await waitUntilIdle(threadID: threadID, commander: commander, timeout: .seconds(15))
        case .waitForCompletion:
            try await waitUntilIdle(threadID: threadID, commander: commander, timeout: timeout)
        }
        try await authorize?()
    }

    func waitUntilIdle(
        threadID: String,
        commander: any CodexSessionCommanding,
        timeout: Duration,
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while try await commander.isTurnActive(threadID: threadID) {
            guard clock.now < deadline else { throw SessionHandoffError.waitTimedOut }
            try await clock.sleep(for: .milliseconds(750))
        }
    }
}
