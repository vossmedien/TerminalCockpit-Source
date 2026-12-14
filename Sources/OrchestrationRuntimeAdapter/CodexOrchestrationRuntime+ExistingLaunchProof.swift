import CodexAppServerProtocol
import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature

extension CodexOrchestrationRuntime {
    public func existingWorkerLaunchProof(
        accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID, threadID: String?,
    ) async throws -> OrchestrationExistingLaunchProof? {
        let scope = accountID.rawValue.uuidString + "/" + sessionID.rawValue.uuidString
        guard persistenceScope == scope, historyAccountID == accountID,
              let terminal = try await existingTerminalConnection(accountID: accountID),
              let connection = connections[accountID], !isShutDown,
              connection.profile.expectedProviderAccountID?.isEmpty == false,
              terminal.runtimeIdentifier == connection.endpoint.runtimeIdentifier else { return nil }
        let generation = lifecycleGeneration
        let process = await connection.server.observeExistingProcess()
        guard process.state == .observed, let identity = process.identity,
              process.runtimeIdentifier == terminal.runtimeIdentifier,
              let thread = try await existingLaunchThread(connection, threadID: threadID) else { return nil }
        try await validateExistingLaunch(connection, thread: thread, process: process, generation: generation)
        return OrchestrationExistingLaunchProof(
            accountID: accountID, sessionID: sessionID, historyAccountID: historyAccountID,
            threadID: thread.id, runtimeIdentifier: terminal.runtimeIdentifier,
            processID: identity.processIdentifier,
            processStartedAt: Date(timeIntervalSince1970: Double(identity.seconds) + Double(identity.microseconds) /
                1e6),
            workingDirectory: thread.cwd, model: thread.model, reasoningEffort: thread.reasoningEffort,
            // 0.162.1 thread/read has no approval/sandbox fields and no settings-read method.
            // Do not substitute requested values or use thread/resume/update as a reader.
            permissions: nil, originalConfigurationConfirmed: false,
            validateBinding: {
                try await self.validateExistingLaunch(
                    connection, thread: thread, process: process, generation: generation,
                )
            },
        )
    }

    private struct LoadedLaunchThreads: Decodable, Sendable {
        let data: [String]
        let nextCursor: String?
    }

    private func existingLaunchThread(
        _ connection: OrchestrationConnection, threadID: String?,
    ) async throws -> ThreadRecord? {
        let loaded: LoadedLaunchThreads = try await connection.client.request(
            method: "thread/loaded/list", params: JSONValue.object(["limit": .number(100)]),
            as: LoadedLaunchThreads.self,
        )
        // A missing/ambiguous page is uncertainty, never permission to choose a history thread.
        guard loaded.nextCursor == nil, let id = threadID ?? (loaded.data.count == 1 ? loaded.data.first : nil),
              loaded.data.contains(id) else { return nil }
        let thread = try await connection.client.readThread(id: id, includeTurns: false).thread
        guard thread.id == id, ["idle", "active", "systemError"].contains(Self.statusString(thread.status) ?? "")
        else { return nil }
        return thread
    }

    private func validateExistingLaunch(
        _ connection: OrchestrationConnection, thread: ThreadRecord,
        process: CodexServerProcessObservation, generation: UInt64,
    ) async throws {
        let accountID = connection.profile.accountID
        guard !isShutDown, lifecycleGeneration == generation,
              connections[accountID]?.client === connection.client,
              ownedServers[accountID]?.server === connection.server else { throw OrchestrationError.stale }
        try await Self.verifyAccount(
            connection.client,
            expectedProviderAccountID: connection.profile.expectedProviderAccountID,
        )
        try await revalidateProfile(connection.profile, accountID: accountID, generation: generation)
        guard let current = try await existingLaunchThread(connection, threadID: thread.id),
              current.createdAt == thread.createdAt, current.cwd == thread.cwd,
              current.model == thread.model, current.reasoningEffort == thread.reasoningEffort,
              await connection.server.observeExistingProcess() == process,
              !isShutDown, lifecycleGeneration == generation,
              connections[accountID]?.client === connection.client,
              ownedServers[accountID]?.server === connection.server else { throw OrchestrationError.stale }
    }
}
