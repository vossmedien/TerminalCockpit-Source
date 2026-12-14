import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature
import os

struct EvaluationThreadStartParams: Encodable, Sendable {
    let model: String?
    let cwd: String
    let approvalPolicy: String
    let sandbox: String
    let developerInstructions: String
    let ephemeral: Bool
    let config = CodexOrchestrationRuntime.compactionConfiguration

    init(
        model: String?, cwd: String, developerInstructions: String, ephemeral: Bool,
        permissions: SessionPermissionConfiguration,
    ) {
        self.model = model
        self.cwd = cwd
        self.developerInstructions = developerInstructions
        self.ephemeral = ephemeral
        approvalPolicy = permissions.approvalPolicy.rawValue
        sandbox = permissions.sandboxMode.rawValue
    }
}

extension CodexOrchestrationRuntime {
    /// A provider selection can outlive its original Codex thread. Native evidence, not the ID's
    /// spelling, proves that this is still our coordinator before the existing strict resume.
    public func restoreCoordinatorThread(
        accountID: AccountID, threadID: String, permissions: SessionPermissionConfiguration,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        try await authorize()
        guard !evaluationInProgress, !threadID.isEmpty else { throw OrchestrationError.notManaged }
        evaluationInProgress = true
        defer { evaluationInProgress = false }
        try await configureCoordinatorPermissions(accountID: accountID, to: permissions, authorize: authorize)
        let connection = try await connection(for: accountID)
        let binding = try await coordinatorPermissionBinding(
            accountID: accountID,
            client: connection.client,
            authorize: authorize,
        )
        let stored = try await connection.client.readThread(id: threadID, includeTurns: false).thread
        try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
        try requireStoredCoordinatorThread(stored, expectedID: threadID)
        _ = try await evaluationThread(
            accountID: accountID, proposedID: threadID, model: nil, client: connection.client, authorize: authorize,
        )
        try await authorize()
    }

    func requireStoredCoordinatorThread(_ thread: ThreadRecord, expectedID: String) throws {
        guard !expectedID.isEmpty, thread.id == expectedID,
              canonical(thread.cwd) == canonical(neutralDirectory.path), Self.statusString(thread.status) != "active"
        else { throw OrchestrationError.notManaged }
    }

    func evaluationThread(
        accountID: AccountID,
        proposedID: String?,
        model: OrchestrationModelSelection?,
        client: CodexAppServerClient,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> String {
        try await authorize?()
        try Task.checkCancellation()
        let binding = try await coordinatorPermissionBinding(accountID: accountID, client: client, authorize: authorize)
        try FileManager.default.createDirectory(
            at: neutralDirectory,
            withIntermediateDirectories: true,
        )
        if let owned = evaluationThreads[accountID] {
            guard proposedID == nil || proposedID == owned
            else { throw coordinatorResumeFailure("owned-thread mismatch") }
            return try await resumeEvaluationThread(owned, binding: binding, authorize: authorize)
        }
        if let proposedID {
            guard !proposedID.isEmpty,
                  !attachedContexts.keys.contains(where: {
                      $0.accountID == accountID && $0.threadID == proposedID
                  })
            else { throw coordinatorResumeFailure("proposed-thread attachment conflict") }
            // Resume overrides are not ownership evidence. Read the persisted coordinator first.
            let stored = try await client.readThread(id: proposedID, includeTurns: false).thread
            try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
            try requireStoredCoordinatorThread(stored, expectedID: proposedID)
            _ = try await resumeEvaluationThread(
                proposedID, binding: binding, authorize: authorize,
            )
            evaluationThreads[accountID] = proposedID
            return proposedID
        }
        return try await startEvaluationThread(model: model, binding: binding, authorize: authorize)
    }

    private func startEvaluationThread(
        model: OrchestrationModelSelection?, binding: CoordinatorPermissionBinding,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> String {
        let result: ThreadOperationResult = try await binding.client.request(
            method: "thread/start",
            params: EvaluationThreadStartParams(
                model: model?.model,
                cwd: neutralDirectory.path,
                developerInstructions: Self.evaluationInstructions,
                ephemeral: evaluationIsEphemeral,
                permissions: binding.permissions,
            ),
            as: ThreadOperationResult.self, authorize: { [weak self] in
                guard let self else { throw CancellationError() }
                try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
            },
        )
        try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
        try confirmCoordinatorPermissionEcho(result, binding: binding)
        guard !result.thread.id.isEmpty, canonical(result.cwd) == canonical(neutralDirectory.path),
              canonical(result.thread.cwd) == canonical(neutralDirectory.path)
        else { throw OrchestrationError.notManaged }
        evaluationThreads[binding.accountID] = result.thread.id
        contextUsage[result.thread.id] = .init(tokens: 0, contextWindow: nil)
        evaluationModels[result.thread.id] = result.model
        return result.thread.id
    }

    func resumeEvaluationThread(
        _ threadID: String,
        binding: CoordinatorPermissionBinding,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> String {
        guard !attachedContexts.keys.contains(where: {
            $0.accountID == binding.accountID && $0.threadID == threadID
        }) else { throw coordinatorResumeFailure("resume attachment conflict") }
        let resumed: ThreadOperationResult
        do {
            resumed = try await binding.client.resumeThread(
                id: threadID,
                cwd: neutralDirectory,
                excludeTurns: true,
                approvalPolicy: binding.permissions.approvalPolicy.rawValue,
                sandbox: binding.permissions.sandboxMode.rawValue,
                developerInstructions: Self.evaluationInstructions,
                config: Self.compactionConfiguration, authorize: { [weak self] in
                    guard let self else { throw CancellationError() }
                    try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
                },
            )
        } catch { throw coordinatorResumeFailure("native thread/resume", error: error) }
        try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
        let recent = try await binding.client.listTurns(
            threadID: threadID,
            limit: 1,
            sortDirection: .descending,
            itemsView: .notLoaded,
        )
        try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
        guard resumed.thread.id == threadID,
              canonical(resumed.cwd) == canonical(neutralDirectory.path),
              canonical(resumed.thread.cwd) == canonical(neutralDirectory.path)
        else { throw coordinatorResumeFailure("resumed identity or directory mismatch") }
        guard Self.statusString(resumed.thread.status) != "active",
              !recent.data.contains(where: { Self.statusString($0.status) == "inProgress" })
        else { throw coordinatorResumeFailure("resumed thread or latest turn active") }
        try await adoptResumedCoordinatorPermissions(resumed, binding: binding, authorize: authorize)
        evaluationModels[threadID] = resumed.model
        return threadID
    }

    private func adoptResumedCoordinatorPermissions(
        _ resumed: ThreadOperationResult, binding: CoordinatorPermissionBinding,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws {
        // Older peers omit both echoes. Present mismatches still require exact native confirmation.
        guard resumed.approvalPolicy != nil || resumed.sandbox != nil else { return }
        guard CoordinatorPermissionEcho.confirms(
            approval: resumed.approvalPolicy, sandbox: resumed.sandbox,
            permissions: binding.permissions, directory: neutralDirectory,
        ) else {
            // Codex 0.163 ignores resume policy overrides on a loaded thread. A cold restore has
            // no registered writer yet; persisted ownership and resumed idle state were verified above.
            guard binding.threadID == nil || binding.threadID == resumed.thread.id else {
                try confirmCoordinatorPermissionEcho(resumed, binding: binding)
                return
            }
            let restoring = binding.threadID == nil
            if restoring {
                evaluationThreads[binding.accountID] = resumed.thread.id
            }
            defer {
                // The proposed-thread caller commits ownership only after successful adoption.
                if restoring, evaluationThreads[binding.accountID] == resumed.thread.id {
                    evaluationThreads[binding.accountID] = nil
                }
            }
            let registered = try await coordinatorPermissionBinding(
                accountID: binding.accountID, client: binding.client, authorize: authorize,
            )
            try await updateCoordinatorPermissions(
                accountID: binding.accountID, threadID: resumed.thread.id,
                to: binding.permissions, authorize: authorize,
            )
            try await requireCoordinatorPermissionBinding(registered, authorize: authorize)
            return
        }
    }

    private func coordinatorResumeFailure(_ phase: String, error: Error? = nil) -> any Error {
        let errorType = error.map { String(reflecting: type(of: $0)) } ?? "none"
        Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "orchestration").error(
            "coordinator resume rejected: \(phase, privacy: .public) type \(errorType, privacy: .public)",
        )
        return Self.classifiedCoordinatorResumeError(error)
    }

    static func classifiedCoordinatorResumeError(_ error: (any Error)?) -> any Error {
        guard let error else { return OrchestrationError.notManaged }
        guard let native = error as? CodexAppServerError else { return error }
        switch native {
        case .requestCancelled:
            return CancellationError()
        case .requestTimedOut, .webSocketSendTimedOut:
            return OrchestrationError.evaluationTimedOut
        case .transportClosed, .webSocketConnectionFailed, .notInitialized, .incompleteMessage:
            return OrchestrationError.unavailable
        default:
            // Preserve cancellations, policy failures and unknown native errors; an RPC failure
            // does not prove that this session's original ownership changed.
            return error
        }
    }
}
