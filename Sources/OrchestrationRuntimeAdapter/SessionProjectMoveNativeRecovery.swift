import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation

enum SessionProjectMoveNativeRecovery {
    static func restore(
        _ request: SessionProjectMoveRequest, client: CodexAppServerClient, runtimeIdentifier: String,
        before: ThreadOperationResult?, originalGoal: ThreadGoal?, configuration: [String: JSONValue]?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> SessionProjectMoveProof {
        let source = request.source
        try await authorize()
        let thread = try await client.readThread(id: source.threadID).thread
        let goal = try await client.readGoal(threadID: source.threadID)
        guard thread.id == source.threadID,
              [source.workingDirectory, request.destination.workingDirectory].contains(thread.cwd),
              SessionProjectMoveNativeGoal.preservesIdentity(goal, originalGoal),
              goal?.status == originalGoal?.status || goal?.status == .paused else {
            throw SessionProjectMoveError.nativeUnconfirmed
        }
        try await SessionProjectMoveNativeOperation.requireQuiescent(client, threadID: source.threadID)
        if let before {
            try await restoreSettings(
                request, client: client, before: before, originalGoal: originalGoal, goal: goal,
                loaded: SessionProjectMoveNativeOperation.status(thread) != "notLoaded",
                configuration: configuration, authorize: authorize,
            )
        } else {
            // No confirmed settings snapshot: only an unloaded, unchanged source permits a Goal-only recovery.
            guard SessionProjectMoveNativeOperation.status(thread) == "notLoaded",
                  thread.cwd == source.workingDirectory else {
                throw SessionProjectMoveError.nativeUnconfirmed
            }
            _ = try await SessionProjectMoveNativeGoal.releaseAndRestore(
                original: originalGoal, frozen: goal, threadID: source.threadID, client: client, authorize: authorize,
            )
        }
        return try await confirmedSourceProof(
            request,
            client: client,
            runtimeIdentifier: runtimeIdentifier,
            originalGoal: originalGoal,
        )
    }

    private static func confirmedSourceProof(
        _ request: SessionProjectMoveRequest, client: CodexAppServerClient, runtimeIdentifier: String,
        originalGoal: ThreadGoal?,
    ) async throws -> SessionProjectMoveProof {
        let source = request.source
        let finalThread = try await client.readThread(id: source.threadID).thread
        let finalGoal = try await client.readGoal(threadID: source.threadID)
        guard finalThread.cwd == source.workingDirectory,
              SessionProjectMoveNativeOperation.status(finalThread) == "notLoaded",
              SessionProjectMoveNativeGoal.preservesIdentity(finalGoal, originalGoal),
              finalGoal?.status == originalGoal?.status else {
            throw SessionProjectMoveError.nativeUnconfirmed
        }
        let proof = try SessionProjectMoveNativeGoal.proof(
            request,
            runtimeIdentifier: runtimeIdentifier,
            goal: finalGoal,
        )
        return .init(
            threadID: proof.threadID,
            workingDirectory: source.workingDirectory,
            runtimeIdentifier: proof.runtimeIdentifier,
            goalSHA256: proof.goalSHA256,
            goalCreatedAt: proof.goalCreatedAt,
            goalTokensUsed: proof.goalTokensUsed,
            goalTimeUsedSeconds: proof.goalTimeUsedSeconds,
            goalIdentitySHA256: proof.goalIdentitySHA256,
        )
    }

    private static func restoreSettings(
        _ request: SessionProjectMoveRequest, client: CodexAppServerClient, before: ThreadOperationResult,
        originalGoal: ThreadGoal?, goal: ThreadGoal?, loaded: Bool, configuration: [String: JSONValue]?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        let source = request.source
        // An earlier release may already have restored an active Goal. Freeze it while still
        // unloaded before any cold resume; source overrides prevent the server-default reset.
        if let goal, ![.paused, .complete].contains(goal.status), loaded {
            throw SessionProjectMoveError.nativeUnconfirmed
        }
        let frozen = try await SessionProjectMoveNativeGoal.freeze(
            goal, threadID: source.threadID, client: client, authorize: authorize,
        )
        let current = try await SessionProjectMoveNativeOperation.currentSettings(
            request, client: client, loaded: loaded, configuration: configuration, authorize: authorize,
        )
        guard settingsCanRestore(current, before: before, request: request) else {
            throw SessionProjectMoveError.sourceChanged
        }
        var changes: [String: JSONValue] = [
            "threadId": .string(source.threadID), "cwd": .string(source.workingDirectory),
        ]
        changes["sandboxPolicy"] = before.sandbox
        try await SessionProjectMoveNativeOperation.requireQuiescent(client, threadID: source.threadID)
        guard try await client.readGoal(threadID: source.threadID) == frozen else {
            throw SessionProjectMoveError.sourceChanged
        }
        // The websocket writer is ordered. Its final authorization must never issue nested RPCs.
        _ = try await client.request(
            method: "thread/settings/update", params: JSONValue.object(changes), as: EmptyResult.self,
            authorize: authorize,
        )
        let restored = try await client.resumeThread(id: source.threadID, excludeTurns: true, authorize: authorize)
        guard restored.cwd == source.workingDirectory, settingsMatch(restored, before) else {
            throw SessionProjectMoveError.nativeUnconfirmed
        }
        _ = try await SessionProjectMoveNativeGoal.releaseAndRestore(
            original: originalGoal, frozen: frozen, threadID: source.threadID, client: client, authorize: authorize,
        )
    }

    static func settingsCanRestore(
        _ current: ThreadOperationResult, before: ThreadOperationResult, request: SessionProjectMoveRequest,
    ) -> Bool {
        guard [request.source.workingDirectory, request.destination.workingDirectory].contains(current.cwd)
        else { return false }
        let targetSandbox = try? SessionProjectMoveNativeOperation.destinationSandbox(before.sandbox, request: request)
        return settingsMatch(current, before, includeSandbox: false)
            && (current.sandbox == before.sandbox || current.sandbox == targetSandbox)
    }

    private static func settingsMatch(
        _ lhs: ThreadOperationResult, _ rhs: ThreadOperationResult, includeSandbox: Bool = true,
    ) -> Bool {
        lhs.thread.id == rhs.thread.id && lhs.thread.sessionId == rhs.thread.sessionId
            && lhs.model == rhs.model && lhs.modelProvider == rhs.modelProvider && lhs.reasoningEffort == rhs
            .reasoningEffort
            && lhs.serviceTier == rhs.serviceTier && lhs.approvalPolicy == rhs.approvalPolicy
            && lhs.activePermissionProfile == rhs
            .activePermissionProfile && (!includeSandbox || lhs.sandbox == rhs.sandbox)
    }
}
