import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import Foundation

public extension AppServerSessionSource {
    /// Only this short-lived server owns preparation. Its exit is the writer-release boundary.
    func prepareExternalHandoff(
        existingThreadID: String?, workingDirectory: URL, envelope: CodexHandoffEnvelope,
    ) async throws -> String {
        try await prepareExternalHandoff(
            existingThreadID: existingThreadID, workingDirectory: workingDirectory, envelope: envelope, authorize: {},
        )
    }

    func prepareExternalHandoff(
        existingThreadID: String?, workingDirectory: URL, envelope: CodexHandoffEnvelope,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> String {
        try await authorize()
        let isolated = isolatedHandoffSource()
        do {
            let threadID = try await preparedExternalHandoffThread(
                existingThreadID, isolated: isolated, workingDirectory: workingDirectory, envelope: envelope,
                authorize: authorize,
            )
            // `injectHandoff` releases the target's writer itself (`thread/unsubscribe`), so the
            // handover is complete here and this short-lived server is retired. Proving that its
            // whole process tree ended (MCP helpers end after their parent) is cleanup: it must not
            // discard a target that already carries the context.
            await isolated.stop()
            return threadID
        } catch {
            await isolated.stop()
            throw error
        }
    }

    private func preparedExternalHandoffThread(
        _ existingThreadID: String?,
        isolated: AppServerSessionSource,
        workingDirectory: URL,
        envelope: CodexHandoffEnvelope,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> String {
        let threadID: String = if let existingThreadID {
            existingThreadID
        } else {
            try await isolated.startExternalHandoffThread(
                workingDirectory: workingDirectory, envelope: envelope, authorize: authorize,
            )
        }
        do {
            try await isolated.injectHandoff(
                threadID: threadID, envelope: envelope, nativeConfigurationPrepared: existingThreadID == nil,
                authorize: authorize,
            )
            return threadID
        } catch let error as CodexAppServerError where existingThreadID != nil && error.isMissingExternalHandoffThread {
            let created = try await isolated.startExternalHandoffThread(
                workingDirectory: workingDirectory,
                envelope: envelope,
                authorize: authorize,
            )
            try await injectNewExternalHandoff(isolated, threadID: created, envelope: envelope, authorize: authorize)
            return created
        } catch {
            guard existingThreadID == nil else { throw error }
            let dropped = await isolated.dropPreparedTarget(threadID)
            throw CodexHandoffPreparationError.injectionFailed(
                reason: error.localizedDescription, leftoverThreadID: dropped ? nil : threadID,
            )
        }
    }

    private func startExternalHandoffThread(
        workingDirectory: URL,
        envelope: CodexHandoffEnvelope,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> String {
        guard let permissions = envelope.permissions else {
            return try await startSession(
                workingDirectory: workingDirectory, model: envelope.model,
                developerInstructions: envelope.developerInstructions,
                authorize: authorize,
            ).threadID
        }
        guard let data = envelope.configuration else { throw CodexInstructionSourceError.runtimeUnavailable }
        let config = try Self.nativeStartConfiguration(
            JSONDecoder().decode([String: JSONValue].self, from: data),
            model: envelope.model, reasoningEffort: envelope.reasoningEffort,
        )
        let client = try await appServerConnection()
        let result = try await client.request(
            method: "thread/start", params: ThreadStartParams(
                model: envelope.model, cwd: workingDirectory.path,
                developerInstructions: envelope.developerInstructions,
                approvalPolicy: permissions.approvalPolicy.rawValue, sandbox: permissions.sandboxMode.rawValue,
                config: config, historyMode: "legacy",
            ), as: ThreadOperationResult.self, authorize: authorize,
        )
        do {
            guard result.cwd == workingDirectory.path
            else { throw CodexAppServerError.invalidMessage("handoff_cwd_mismatch") }
            try Self.validateHandoffTarget(result, envelope: envelope)
        } catch {
            _ = await dropPreparedTarget(result.thread.id)
            throw error
        }
        return result.thread.id
    }

    private func injectNewExternalHandoff(
        _ isolated: AppServerSessionSource, threadID: String, envelope: CodexHandoffEnvelope,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        do {
            try await isolated.injectHandoff(
                threadID: threadID, envelope: envelope, nativeConfigurationPrepared: true, authorize: authorize,
            )
        } catch {
            let dropped = await isolated.dropPreparedTarget(threadID)
            throw CodexHandoffPreparationError.injectionFailed(
                reason: error.localizedDescription, leftoverThreadID: dropped ? nil : threadID,
            )
        }
    }
}

private extension CodexAppServerError {
    var isMissingExternalHandoffThread: Bool {
        guard case let .server(_, message) = self else { return false }
        return message.localizedCaseInsensitiveContains("thread not found")
            || message.localizedCaseInsensitiveContains("no rollout found")
    }
}
