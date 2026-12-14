import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import Foundation

public extension AppServerSessionSource {
    func isTurnActive(threadID: String) async throws -> Bool {
        try await appServerConnection().hasActiveTurn(threadID: threadID)
    }

    /// Read-only proof that the terminal submitted this exact text as a native user turn.
    func hasExactUserTurn(threadID: String, text: String) async throws -> Bool {
        let client = try await appServerConnection()
        var cursor: String?
        for _ in 0 ..< 3 {
            let page = try await client.listTurns(
                threadID: threadID, cursor: cursor, limit: 20, sortDirection: .descending, itemsView: .notLoaded,
            )
            for turn in page.data {
                let items = try await readTurnItems(threadID: threadID, turnID: turn.id, matchingTypes: ["userMessage"])
                if items.contains(where: { Self.userTurnText($0) == text }) {
                    return true
                }
            }
            guard let next = page.nextCursor else { return false }
            cursor = next
        }
        return false
    }

    func readHandoffContext(
        threadID: String,
        limits: CodexHandoffLimits,
    ) async throws -> CodexHandoffContext {
        do {
            return try await readNativeHandoffContext(threadID: threadID, limits: limits)
        } catch let error as CodexAppServerError where Self.requiresVisibleHistoryFallback(error) {
            return try await readBoundedVisibleHandoffContext(threadID: threadID, limits: limits)
        }
    }

    private func readNativeHandoffContext(
        threadID: String, limits: CodexHandoffLimits,
    ) async throws -> CodexHandoffContext {
        // Full tool history can exceed the transport frame limit even in one turn. Handoff is a
        // bounded status/context read, so it retains only recent visible items and reports gaps.
        let client = try await appServerConnection()
        let page = try await client.listTurns(
            threadID: threadID, limit: 8, sortDirection: .descending, itemsView: .notLoaded,
        )
        var turns: [JSONValue] = []
        var hasEarlierTurns = page.nextCursor != nil
        for turn in page.data.reversed() {
            let items = try await Self.readNewestTurnItems(
                client: client, threadID: threadID, turnID: turn.id,
                types: ["userMessage", "agentMessage", "plan"], maximumItems: limits.maximumMessages + 1,
            )
            hasEarlierTurns = hasEarlierTurns || items.hasEarlierItems
            turns.append(.object([
                "id": .string(turn.id), "status": turn.status, "items": .array(items.items),
            ]))
        }
        return HandoffContextExtractor(limits: limits).extract(
            from: turns, hasEarlierTurns: hasEarlierTurns,
        )
    }

    /// A loaded target is configured in place. Only a target that is not loaded in this server is
    /// resumed without turns; the app-server confirms its writer lease is released before its TUI starts.
    func injectHandoff(threadID: String, envelope: CodexHandoffEnvelope) async throws {
        try await injectHandoff(threadID: threadID, envelope: envelope, nativeConfigurationPrepared: false)
    }

    func injectHandoff(
        threadID: String, envelope: CodexHandoffEnvelope,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        try await injectHandoff(
            threadID: threadID, envelope: envelope, nativeConfigurationPrepared: false, authorize: authorize,
        )
    }

    internal func injectHandoff(
        threadID: String, envelope: CodexHandoffEnvelope, nativeConfigurationPrepared: Bool,
        authorize: @escaping @Sendable () async throws -> Void = {},
    ) async throws {
        let client = try await appServerConnection()
        let items = [HandoffInjectionItem.make(envelope)]
        do {
            if !nativeConfigurationPrepared || envelope.permissions == nil {
                try await configureLoadedHandoffTarget(
                    client, threadID: threadID, envelope: envelope, authorize: authorize,
                )
            }
            do {
                try await client.injectItems(threadID: threadID, items: items, authorize: authorize)
            } catch {
                let target = try await resumeHandoffTarget(
                    client, threadID: threadID, envelope: envelope, authorize: authorize,
                )
                try Self.validateHandoffTarget(target, envelope: envelope)
                try await client.injectItems(threadID: threadID, items: items, authorize: authorize)
            }
            try await persistHandoffTarget(client, threadID: threadID, envelope: envelope, authorize: authorize)
            try await client.releaseThreadWriter(id: threadID)
        } catch {
            // The target must not stay subscribed after a failed injection, but the original
            // error remains the handoff result and prevents its terminal from being launched.
            _ = try? await client.unsubscribeThread(id: threadID)
            throw error
        }
    }
}

private extension AppServerSessionSource {
    static func userTurnText(_ item: JSONValue) -> String? {
        guard item.objectValue?["type"]?.stringValue == "userMessage" else { return nil }
        let parts = item.objectValue?["content"]?.arrayValue?.compactMap { value -> String? in
            guard value.objectValue?["type"]?.stringValue == "text" else { return nil }
            return value.objectValue?["text"]?.stringValue
        } ?? []
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
}

extension AppServerSessionSource {
    private func configureLoadedHandoffTarget(
        _ client: CodexAppServerClient,
        threadID: String,
        envelope: CodexHandoffEnvelope,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        if envelope.permissions != nil {
            let thread = try await client.readThread(id: threadID).thread
            guard thread.status.objectValue?["type"]?.stringValue == "notLoaded"
            else { throw CodexAppServerError.invalidMessage("handoff_requires_restricted_original_resume") }
            let target = try await resumeHandoffTarget(
                client, threadID: threadID, envelope: envelope, authorize: authorize,
            )
            try Self.validateHandoffTarget(target, envelope: envelope)
            return
        }
        guard envelope.model != nil || envelope.reasoningEffort != nil || envelope.permissions != nil else { return }
        let updated: ThreadSettingsUpdatedNotification
        do {
            updated = try await client.updateThreadSettings(
                id: threadID, model: envelope.model, effort: envelope.reasoningEffort,
                authorize: authorize,
            )
        } catch let error as CodexAppServerError where error.isUnloadedThread {
            let target = try await resumeHandoffTarget(
                client, threadID: threadID, envelope: envelope, authorize: authorize,
            )
            try Self.validateHandoffTarget(target, envelope: envelope)
            return
        }
        if let model = envelope.model, updated.threadSettings.model != model {
            throw CodexAppServerError.invalidMessage("handoff_model_mismatch")
        }
        if let effort = envelope.reasoningEffort, updated.threadSettings.effort != effort {
            throw CodexAppServerError.invalidMessage("handoff_reasoning_effort_mismatch")
        }
    }

    private func resumeHandoffTarget(
        _ client: CodexAppServerClient,
        threadID: String,
        envelope: CodexHandoffEnvelope,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> ThreadOperationResult {
        var config = try envelope.configuration
            .map { try JSONDecoder().decode([String: JSONValue].self, from: $0) } ?? [:]
        if let effort = envelope.reasoningEffort {
            config["model_reasoning_effort"] = .string(effort)
        }
        return try await client.resumeThread(
            id: threadID, model: envelope.model, excludeTurns: true,
            approvalPolicy: envelope.permissions?.approvalPolicy.rawValue,
            sandbox: envelope.permissions?.sandboxMode.rawValue,
            config: config.isEmpty ? nil : config, timeout: .seconds(300),
            authorize: authorize,
        )
    }

    /// `thread/settings/update` configures a newly loaded target, but the first injected item is
    /// what creates its rollout. Resume it once after injection so the saved rollout owns the choice.
    private func persistHandoffTarget(
        _ client: CodexAppServerClient,
        threadID: String,
        envelope: CodexHandoffEnvelope,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        guard envelope.model != nil || envelope.reasoningEffort != nil || envelope.permissions != nil else { return }
        let target = try await resumeHandoffTarget(
            client, threadID: threadID, envelope: envelope, authorize: authorize,
        )
        try Self.validateHandoffTarget(target, envelope: envelope)
    }

    static func validateHandoffTarget(_ target: ThreadOperationResult, envelope: CodexHandoffEnvelope) throws {
        if let permissions = envelope.permissions {
            guard envelope.configuration != nil,
                  target.approvalPolicy?.stringValue == permissions.approvalPolicy.rawValue,
                  target.sandbox?.objectValue?["type"]?.stringValue == sandboxType(permissions.sandboxMode)
            else { throw CodexAppServerError.invalidMessage("handoff_permissions_mismatch") }
        }
        if let model = envelope.model, target.model != model {
            throw CodexAppServerError.invalidMessage("handoff_model_mismatch")
        }
        if let effort = envelope.reasoningEffort, target.reasoningEffort != effort {
            throw CodexAppServerError.invalidMessage("handoff_reasoning_effort_mismatch")
        }
    }
}

extension CodexAppServerError {
    /// A thread this app-server has not loaded yet. Codex 0.157 answers a settings update on it with
    /// "thread not found" instead of "no rollout found"; both mean: resume it first, it is not gone.
    var isUnloadedThread: Bool {
        guard case let .server(_, message) = self else { return false }
        return message.localizedCaseInsensitiveContains("no rollout found")
            || message.localizedCaseInsensitiveContains("thread not found")
    }
}

@_spi(M43Probe)
public extension AppServerSessionSource {
    func materializeInjectedItems(threadID: String, verificationText: String) async throws {
        let client = try await appServerConnection()
        let turn = try await client.startTurn(threadID: threadID, text: verificationText)
        let completed = await client.waitForNotification(
            method: "turn/completed",
            containing: turn.turn.id,
            timeout: .seconds(30),
        )
        if !completed {
            try? await client.interruptTurn(threadID: threadID, turnID: turn.turn.id)
        }
    }
}
