import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

/// One existing native writer. Callers fence the account/backend/process and Cockpit input lane.
enum SessionProjectMoveNativeOperation {
    static func execute(
        _ request: SessionProjectMoveRequest, client: CodexAppServerClient, runtimeIdentifier: String,
        configuration: [String: JSONValue]?,
        previousProof: SessionProjectMoveProof?,
        expectedGoalCreatedAt: Int64?,
        requiresExistingGoal: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> SessionProjectMoveProof {
        let originalGoal: ThreadGoal?
        do {
            originalGoal = try await originalGoalSnapshot(
                request, client: client, runtimeIdentifier: runtimeIdentifier, previousProof: previousProof,
                expectedGoalCreatedAt: expectedGoalCreatedAt, requiresExistingGoal: requiresExistingGoal,
            )
        } catch {
            throw SessionProjectMoveNotStarted(
                cause: (error as? SessionProjectMoveError)?.rawValue ?? String(reflecting: type(of: error)),
            )
        }
        let source = request.source
        var before: ThreadOperationResult?
        do {
            let frozenGoal = try await SessionProjectMoveNativeGoal.freeze(
                originalGoal, threadID: source.threadID, client: client, authorize: authorize,
            )
            let settings = try await currentSettings(
                request, client: client, loaded: false, configuration: configuration, authorize: authorize,
            )
            try requireSource(settings, request: request)
            before = settings
            return try await apply(
                request, client: client, runtimeIdentifier: runtimeIdentifier,
                before: settings, originalGoal: originalGoal, frozenGoal: frozenGoal,
                authorize: authorize,
            )
        } catch {
            // Compensate only this exact quiescent writer. A failed compensation remains unknown
            // in the durable receipt; it never licenses a new request or a replacement thread.
            if let restored = try? await SessionProjectMoveNativeRecovery.restore(
                request, client: client, runtimeIdentifier: runtimeIdentifier, before: before,
                originalGoal: originalGoal, configuration: configuration, authorize: authorize,
            ) {
                throw SessionProjectMoveSourceRestored(
                    proof: restored,
                    cause: (error as? SessionProjectMoveError)?.rawValue ?? String(reflecting: type(of: error)),
                )
            }
            throw error
        }
    }

    private static func originalGoalSnapshot(
        _ request: SessionProjectMoveRequest, client: CodexAppServerClient, runtimeIdentifier: String,
        previousProof: SessionProjectMoveProof?, expectedGoalCreatedAt: Int64?, requiresExistingGoal: Bool,
    ) async throws -> ThreadGoal? {
        try request.validate()
        let source = request.source
        let stored = try await client.readThread(id: source.threadID).thread
        guard stored.id == source.threadID, stored.cwd == source.workingDirectory else {
            throw SessionProjectMoveError.sourceChanged
        }
        try requireIdle(stored)
        // A loaded writer may have a second frontend/subscriber. Do not pause its Goal and then
        // discover that its last subscription cannot be released; the existing STOP owns quiescence.
        guard status(stored) == "notLoaded" else { throw SessionProjectMoveError.busy }
        let originalGoal = try await client.readGoal(threadID: source.threadID)
        guard !requiresExistingGoal || originalGoal != nil else { throw SessionProjectMoveError.routingOwned }
        guard expectedGoalCreatedAt.map({ $0 == originalGoal?.createdAt }) ?? true else {
            throw SessionProjectMoveError.sourceChanged
        }
        guard originalGoal.map({ $0.threadId == source.threadID }) ?? true else {
            throw SessionProjectMoveError.sourceChanged
        }
        let originalProof = try SessionProjectMoveNativeGoal.proof(
            request,
            runtimeIdentifier: runtimeIdentifier,
            goal: originalGoal,
        )
        guard previousProof.map({ originalProof.preservesGoalProgress(since: $0) }) ?? true else {
            throw SessionProjectMoveError.sourceChanged
        }
        return originalGoal
    }

    private static func apply(
        _ request: SessionProjectMoveRequest, client: CodexAppServerClient, runtimeIdentifier: String,
        before: ThreadOperationResult, originalGoal: ThreadGoal?, frozenGoal: ThreadGoal?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> SessionProjectMoveProof {
        let source = request.source
        try await requireQuiescent(client, threadID: source.threadID)
        guard try await client.readGoal(threadID: source.threadID) == frozenGoal else {
            throw SessionProjectMoveError.sourceChanged
        }
        try await authorize()
        var changes: [String: JSONValue] = [
            "threadId": .string(source.threadID), "cwd": .string(request.destination.workingDirectory),
        ]
        let sandbox = try destinationSandbox(before.sandbox, request: request)
        if sandbox != before.sandbox {
            changes["sandboxPolicy"] = sandbox
        }
        _ = try await client.request(
            method: "thread/settings/update", params: JSONValue.object(changes), as: EmptyResult.self,
            authorize: authorize,
        )
        let after = try await client.resumeThread(id: source.threadID, excludeTurns: true, authorize: authorize)
        let goal = try await client.readGoal(threadID: source.threadID)
        guard confirms(before: before, after: after, request: request), goal == frozenGoal else {
            throw SessionProjectMoveError.nativeUnconfirmed
        }
        try await requireQuiescent(client, threadID: source.threadID)
        let final = try await SessionProjectMoveNativeGoal.releaseAndRestore(
            original: originalGoal, frozen: frozenGoal, threadID: source.threadID, client: client, authorize: authorize,
        )
        return try SessionProjectMoveNativeGoal.proof(request, runtimeIdentifier: runtimeIdentifier, goal: final)
    }

    static func confirms(
        before: ThreadOperationResult, after: ThreadOperationResult, request: SessionProjectMoveRequest,
    ) -> Bool {
        guard let sandbox = try? destinationSandbox(before.sandbox, request: request) else { return false }
        return before.thread.id == request.source.threadID && after.thread.id == before.thread.id
            && after.thread.sessionId == before.thread.sessionId
            && after.cwd == request.destination.workingDirectory
            && before.model == after.model && before.modelProvider == after.modelProvider
            && before.reasoningEffort == after.reasoningEffort && before.serviceTier == after.serviceTier
            && before.approvalPolicy == after.approvalPolicy && sandbox == after.sandbox
            && before.activePermissionProfile == after.activePermissionProfile
    }

    static func destinationSandbox(_ value: JSONValue?, request: SessionProjectMoveRequest) throws -> JSONValue {
        guard let value else { throw SessionProjectMoveError.sourceChanged }
        guard var fields = value.objectValue, fields["type"] == .string("workspaceWrite") else { return value }
        guard let roots = fields["writableRoots"]?.arrayValue else { throw SessionProjectMoveError.sourceChanged }
        if roots.isEmpty {
            return value
        } // Codex's implicit current workspace follows cwd.
        guard roots == [.string(request.source.workingDirectory)] else {
            throw SessionProjectMoveError.sourceChanged
        }
        fields["writableRoots"] = .array([.string(request.destination.workingDirectory)])
        return .object(fields)
    }

    static func currentSettings(
        _ request: SessionProjectMoveRequest, client: CodexAppServerClient, loaded: Bool,
        configuration: [String: JSONValue]?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> ThreadOperationResult {
        if loaded {
            return try await client.resumeThread(id: request.source.threadID, excludeTurns: true, authorize: authorize)
        }
        try await authorize()
        let source = request.source
        var config = configuration ?? [:]
        if let effort = source.runtime.reasoningEffort {
            config["model_reasoning_effort"] = .string(effort)
        }
        return try await client.resumeThread(
            id: source.threadID, model: source.runtime.model, cwd: URL(fileURLWithPath: source.workingDirectory),
            excludeTurns: true, approvalPolicy: source.permissions.approvalPolicy.rawValue,
            sandbox: source.permissions.sandboxMode.rawValue,
            config: config.isEmpty ? nil : config,
            authorize: authorize,
        )
    }

    static func requireSource(_ result: ThreadOperationResult, request: SessionProjectMoveRequest) throws {
        let source = request.source
        guard result.thread.id == source.threadID, result.cwd == source.workingDirectory,
              result.model == source.runtime.model, result.reasoningEffort == source.runtime.reasoningEffort,
              result.approvalPolicy == .string(source.permissions.approvalPolicy.rawValue),
              result.sandbox?.objectValue?["type"]?.stringValue == sandboxType(source.permissions.sandboxMode)
        else { throw SessionProjectMoveError.sourceChanged }
    }

    private static func requireIdle(_ thread: ThreadRecord) throws {
        guard ["idle", "notLoaded"].contains(status(thread)) else { throw SessionProjectMoveError.busy }
    }

    static func requireQuiescent(_ client: CodexAppServerClient, threadID: String) async throws {
        try await requireIdle(client.readThread(id: threadID).thread)
        guard try await !client.hasActiveTurn(threadID: threadID) else { throw SessionProjectMoveError.busy }
        let terminals = try await client.request(
            method: "thread/backgroundTerminals/list", params: ThreadBackgroundTerminalsListParams(threadId: threadID),
            as: ThreadBackgroundTerminalsListResult.self,
        )
        let children = try await client.listThreads(.init(
            limit: 100, ancestorThreadId: threadID, sourceKinds: ThreadListParams.allSourceKinds,
        ))
        guard terminals.data.isEmpty, terminals.nextCursor == nil, children.nextCursor == nil,
              children.data.allSatisfy({ ["notLoaded", "systemError"].contains(status($0)) }) else {
            throw SessionProjectMoveError.busy
        }
    }

    static func status(_ thread: ThreadRecord) -> String {
        thread.status.stringValue ?? thread.status.objectValue?["type"]?.stringValue ?? "unknown"
    }

    private static func sandboxType(_ mode: CodexSandboxMode) -> String {
        switch mode {
        case .readOnly: "readOnly"
        case .workspaceWrite: "workspaceWrite"
        case .fullAccess: "dangerFullAccess"
        }
    }
}
