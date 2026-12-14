import CodexAppServerProtocol

public extension CodexAppServerClient {
    /// Updates the existing writer's settings; omitted fields keep their native values.
    func updateThreadSettings(
        id: String,
        model: String?,
        effort: String?,
        serviceTier: ThreadSettingsUpdateParams.ServiceTierChange? = nil,
        approvalPolicy: JSONValue? = nil,
        sandboxPolicy: JSONValue? = nil,
        timeout: Duration = .seconds(30),
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> ThreadSettingsUpdatedNotification {
        // Codex emits no update event for unchanged settings. Read model/effort first so an
        // acknowledged no-op cannot turn into a 30-second handoff failure.
        // Each read has its own `timeout`; update and its event share one, so a stalled read never
        // starves the real update. Ceiling: three times `timeout` for the whole call.
        if serviceTier == nil, approvalPolicy == nil, sandboxPolicy == nil,
           let thread = try? await readThread(id: id, timeout: timeout).thread, thread.id == id,
           let currentModel = thread.model,
           model == nil || model == currentModel, effort == nil || effort == thread.reasoningEffort {
            try Task.checkCancellation()
            try await authorize?()
            return .init(
                threadId: id, threadSettings: .init(model: currentModel, effort: thread.reasoningEffort),
            )
        }
        let params = ThreadSettingsUpdateParams(
            threadId: id, model: model, effort: effort, serviceTier: serviceTier,
            approvalPolicy: approvalPolicy, sandboxPolicy: sandboxPolicy,
        )
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        let remaining = { max(Duration.zero, clock.now.duration(to: deadline)) }
        let generation = await notificationInbox.state().generation
        _ = try await request(
            method: "thread/settings/update", params: params, as: EmptyResult.self, timeout: remaining(),
            authorize: authorize,
        )
        return try await acknowledgedSettings(
            params, after: generation, remaining: remaining, readTimeout: timeout, authorize: authorize,
        )
    }

    /// Drops this connection's subscription, so the server unloads a thread another client owns next.
    func unsubscribeThread(
        id: String,
        timeout: Duration = .seconds(30),
    ) async throws -> ThreadUnsubscribeResponse {
        try await request(
            method: "thread/unsubscribe",
            params: ThreadArchiveParams(threadId: id),
            as: ThreadUnsubscribeResponse.self,
            timeout: timeout,
        )
    }

    /// The native `unsubscribed` status is the server's writer-release acknowledgement.
    /// A `thread/closed` event is not guaranteed for a just-created, injected rollout.
    func releaseThreadWriter(id: String, timeout: Duration = .seconds(30)) async throws {
        let response = try await unsubscribeThread(id: id, timeout: timeout)
        guard response.status == .unsubscribed || response.status == .notLoaded
            || response.status == .notSubscribed
        else { throw CodexAppServerError.invalidMessage("thread_unsubscribe_status") }
    }
}

private extension CodexAppServerClient {
    func acknowledgedSettings(
        _ params: ThreadSettingsUpdateParams, after generation: UInt64, remaining: () -> Duration,
        readTimeout: Duration, authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> ThreadSettingsUpdatedNotification {
        if let notification = await nextNotification(
            after: generation, method: "thread/settings/updated", containing: params.threadId, timeout: remaining(),
        ), let payload = notification.params,
        let updated = try? payload.decode(ThreadSettingsUpdatedNotification.self), updated.threadId == params.threadId {
            guard Self.confirmsSettings(
                updated.threadSettings, params: params,
                cwd: payload.objectValue?["threadSettings"]?.objectValue?["cwd"]?.stringValue,
            ) else { throw CodexAppServerError.invalidMessage("thread_settings_not_applied") }
            // The change is already applied natively; report it even if the caller was cancelled meanwhile.
            return updated
        }
        try Task.checkCancellation()
        // thread/read exposes model/effort, but no permission/tier snapshot in native 0.162.1.
        // Never use resume as a getter: an intervening unload could cold-resume an active Goal.
        if params.serviceTier == nil, params.approvalPolicy == nil, params.sandboxPolicy == nil,
           let thread = try? await readThread(id: params.threadId, timeout: readTimeout).thread,
           thread.id == params.threadId, let model = thread.model {
            let current = ThreadSettings(model: model, effort: thread.reasoningEffort)
            if Self.confirmsSettings(current, params: params) {
                try await authorize?()
                return .init(threadId: params.threadId, threadSettings: current)
            }
        }
        throw CodexAppServerError.requestTimedOut(method: "thread/settings/updated")
    }

    static func confirmsSettings(
        _ current: ThreadSettings, params: ThreadSettingsUpdateParams, cwd: String? = nil,
    ) -> Bool {
        guard params.model == nil || params.model == current.model,
              params.effort == nil || params.effort == current.effort,
              params.approvalPolicy == nil || params.approvalPolicy == current.approvalPolicy
        else { return false }
        switch params.serviceTier {
        case let .set(tier) where current.serviceTier != tier: return false
        case .clear where current.serviceTier != nil && current.serviceTier != "default": return false
        default: break
        }
        guard let expected = params.sandboxPolicy else { return true }
        guard let actual = current.sandboxPolicy else { return false }
        return normalizedSandbox(expected, cwd: cwd) == normalizedSandbox(actual, cwd: cwd)
    }

    static func normalizedSandbox(_ value: JSONValue, cwd: String?) -> JSONValue {
        guard var fields = value.objectValue else { return value }
        // Native 0.162.1 expands absent false flags and removes the implicit cwd from roots.
        let type = fields["type"]?.stringValue
        let flags = type == "workspaceWrite" ? ["networkAccess", "excludeSlashTmp", "excludeTmpdirEnvVar"]
            : type == "readOnly" ? ["networkAccess"] : []
        for key in flags where fields[key] == .bool(false) {
            fields.removeValue(forKey: key)
        }
        if type == "workspaceWrite", let roots = fields["writableRoots"]?.arrayValue {
            let explicit = roots.filter { cwd == nil || $0.stringValue != cwd }
            fields["writableRoots"] = explicit.isEmpty ? nil : .array(explicit)
        }
        return .object(fields)
    }
}
