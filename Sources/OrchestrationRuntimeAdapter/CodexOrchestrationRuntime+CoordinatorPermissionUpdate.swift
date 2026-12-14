import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature
import os

private let coordinatorPermissionLog = Logger(
    subsystem: "de.exampleorg.TerminalCockpit", category: "coordinator-permissions",
)

struct CoordinatorPermissionSelection: Equatable, Sendable {
    let profile: CodexOrchestrationProfile
    let permissions: SessionPermissionConfiguration
}

struct CoordinatorPermissionBinding: Sendable {
    let accountID: AccountID
    let threadID: String?
    let client: CodexAppServerClient
    let profile: CodexOrchestrationProfile
    let generation: UInt64
    let selection: CoordinatorPermissionSelection?

    var permissions: SessionPermissionConfiguration {
        selection?.permissions ?? .restrictiveFallback
    }
}

public extension CodexOrchestrationRuntime {
    /// Changes only the existing coordinator writer's service tier; no thread is loaded or resumed.
    func updateCoordinatorFastMode(
        accountID: AccountID, threadID: String, enabled: Bool,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        guard !isShutDown, !threadID.isEmpty, evaluationThreads[accountID] == threadID,
              let client = connections[accountID]?.client
        else { throw OrchestrationError.permissionUpdateUnsupported }
        let binding = try await coordinatorPermissionBinding(accountID: accountID, client: client, authorize: authorize)
        guard binding.threadID == threadID else { throw OrchestrationError.permissionChanged }
        let stored = try await client.readThread(id: threadID, includeTurns: false).thread
        try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
        guard stored.id == threadID, canonical(stored.cwd) == canonical(neutralDirectory.path)
        else { throw OrchestrationError.permissionUpdateUnsupported }
        let updated = try await writeCoordinatorFastMode(enabled, binding: binding, authorize: authorize)
        try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
        guard updated.threadId == threadID,
              (updated.threadSettings.serviceTier == Self.fastServiceTier) == enabled,
              stored.model.map({ updated.threadSettings.model == $0 }) ?? true,
              stored.reasoningEffort.map({ updated.threadSettings.effort == $0 }) ?? true
        else { throw OrchestrationError.stale }
    }

    /// Changes only an existing, registered coordinator writer; never loads or resumes a thread.
    func updateCoordinatorPermissions(
        accountID: AccountID, threadID: String, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        guard !isShutDown, !threadID.isEmpty, evaluationThreads[accountID] == threadID,
              let client = connections[accountID]?.client
        else { throw OrchestrationError.permissionUpdateUnsupported }
        let binding = try await coordinatorPermissionBinding(accountID: accountID, client: client, authorize: authorize)
        guard binding.threadID == threadID else { throw OrchestrationError.permissionChanged }
        let stored = try await client.readThread(id: threadID, includeTurns: false).thread
        try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
        guard stored.id == threadID, canonical(stored.cwd) == canonical(neutralDirectory.path)
        else { throw OrchestrationError.permissionUpdateUnsupported }
        let updated = try await writeCoordinatorPermissions(permissions, binding: binding, authorize: authorize)
        try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
        guard updated.threadId == threadID,
              CodexPermissionUpdate.confirms(
                  updated.threadSettings,
                  permissions: permissions,
                  directory: neutralDirectory,
              ),
              stored.model.map({ updated.threadSettings.model == $0 }) ?? true,
              stored.reasoningEffort.map({ updated.threadSettings.effort == $0 }) ?? true
        else { throw OrchestrationError.stale }
        coordinatorPermissionSelections[accountID] = .init(profile: binding.profile, permissions: permissions)
    }

    /// Stages an authorized choice only. Normal start/resume must still confirm its native echo.
    func configureCoordinatorPermissions(
        accountID: AccountID, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        let generation = lifecycleGeneration
        guard !isShutDown else {
            coordinatorPermissionLog.error("permission stage rejected: coordinator shut down")
            throw OrchestrationError.permissionUpdateUnsupported
        }
        try await authorize?()
        let profile = try await validatedProfile(accountID)
        try await authorize?()
        try Task.checkCancellation()
        guard !isShutDown, lifecycleGeneration == generation,
              connections[accountID].map({ $0.profile == profile }) ?? true
        else { throw OrchestrationError.permissionChanged }
        coordinatorPermissionSelections[accountID] = .init(profile: profile, permissions: permissions)
    }
}

extension CodexOrchestrationRuntime {
    func coordinatorPermissionBinding(
        accountID: AccountID, client: CodexAppServerClient,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> CoordinatorPermissionBinding {
        guard !isShutDown, let connection = connections[accountID], connection.client === client else {
            let shutdown = isShutDown
            let connected = connections[accountID] != nil
            coordinatorPermissionLog.error(
                "permission binding rejected: shutDown=\(shutdown) connected=\(connected)",
            )
            throw OrchestrationError.permissionUpdateUnsupported
        }
        let binding = CoordinatorPermissionBinding(
            accountID: accountID, threadID: evaluationThreads[accountID], client: client,
            profile: connection.profile, generation: lifecycleGeneration,
            selection: coordinatorPermissionSelections[accountID],
        )
        try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
        return binding
    }

    func requireCoordinatorPermissionBinding(
        _ binding: CoordinatorPermissionBinding, authorize: (@Sendable () async throws -> Void)?,
    ) async throws {
        try Task.checkCancellation()
        guard coordinatorPermissionBindingMatches(binding) else { throw OrchestrationError.permissionChanged }
        let profile = try await validatedProfile(binding.accountID)
        try await authorize?()
        try Task.checkCancellation()
        guard profile == binding.profile, coordinatorPermissionBindingMatches(binding)
        else { throw OrchestrationError.permissionChanged }
    }

    func confirmCoordinatorPermissionEcho(
        _ result: ThreadOperationResult, binding: CoordinatorPermissionBinding,
    ) throws {
        guard CoordinatorPermissionEcho.confirms(
            approval: result.approvalPolicy, sandbox: result.sandbox,
            permissions: binding.permissions, directory: neutralDirectory,
        ) else {
            let approvalMatches = result.approvalPolicy == .string(binding.permissions.approvalPolicy.rawValue)
            let sandboxTypeMatches = result.sandbox?.objectValue?["type"]
                == .string(Self.sandboxResponseType(binding.permissions.sandboxMode))
            let nativeSandboxType = result.sandbox?.objectValue?["type"]?.stringValue ?? "missing"
            coordinatorPermissionLog.error(
                "native echo rejected: approval=\(approvalMatches) sandbox=\(sandboxTypeMatches)",
            )
            coordinatorPermissionLog.error(
                "native echo sandbox type=\(nativeSandboxType, privacy: .public)",
            )
            throw OrchestrationError.permissionUpdateUnsupported
        }
    }
}

private extension CodexOrchestrationRuntime {
    func writeCoordinatorFastMode(
        _ enabled: Bool, binding: CoordinatorPermissionBinding,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> ThreadSettingsUpdatedNotification {
        guard let threadID = binding.threadID else { throw OrchestrationError.permissionUpdateUnsupported }
        do {
            return try await binding.client.updateThreadSettings(
                id: threadID, model: nil, effort: nil,
                serviceTier: enabled ? .set(Self.fastServiceTier) : .clear,
                authorize: { [weak self] in
                    guard let self else { throw CancellationError() }
                    try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
                },
            )
        } catch let CodexAppServerError.server(code, _) where code == -32601 {
            throw OrchestrationError.permissionUpdateUnsupported
        }
    }

    func coordinatorPermissionBindingMatches(_ binding: CoordinatorPermissionBinding) -> Bool {
        !isShutDown && lifecycleGeneration == binding.generation
            && connections[binding.accountID]?.client === binding.client
            && connections[binding.accountID]?.profile == binding.profile
            && evaluationThreads[binding.accountID] == binding.threadID
            && coordinatorPermissionSelections[binding.accountID] == binding.selection
            && (binding.selection.map { $0.profile == binding.profile } ?? true)
            && !attachedContexts.keys.contains { $0.accountID == binding.accountID && $0.threadID == binding.threadID }
    }

    func writeCoordinatorPermissions(
        _ permissions: SessionPermissionConfiguration, binding: CoordinatorPermissionBinding,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> ThreadSettingsUpdatedNotification {
        guard let threadID = binding.threadID else { throw OrchestrationError.permissionUpdateUnsupported }
        do {
            return try await binding.client.updateThreadSettings(
                id: threadID, model: nil, effort: nil,
                approvalPolicy: .string(permissions.approvalPolicy.rawValue),
                sandboxPolicy: CodexPermissionUpdate.sandbox(permissions, directory: neutralDirectory),
                authorize: { [weak self] in
                    guard let self else { throw CancellationError() }
                    try await requireCoordinatorPermissionBinding(binding, authorize: authorize)
                },
            )
        } catch let CodexAppServerError.server(code, _) where code == -32601 {
            throw OrchestrationError.permissionUpdateUnsupported
        }
    }
}

public extension IsolatedOrchestrationRuntime {
    func updateCoordinatorFastMode(
        accountID: AccountID, threadID: String, enabled: Bool,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        try await coordinator.updateCoordinatorFastMode(
            accountID: accountID, threadID: threadID, enabled: enabled,
            authorize: { [weak self] in
                guard let self else { throw CancellationError() }
                try await authorizeCoordinatorPermissions(authorize)
            },
        )
        try await authorizeCoordinatorPermissions(authorize)
    }

    func updateCoordinatorPermissions(
        accountID: AccountID, threadID: String, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        try await coordinator.updateCoordinatorPermissions(
            accountID: accountID, threadID: threadID, to: permissions,
            authorize: { [weak self] in
                guard let self else { throw CancellationError() }
                try await authorizeCoordinatorPermissions(authorize)
            },
        )
        try await authorizeCoordinatorPermissions(authorize)
    }

    func configureCoordinatorPermissions(
        accountID: AccountID, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        try await coordinator.configureCoordinatorPermissions(
            accountID: accountID, to: permissions,
            authorize: { [weak self] in
                guard let self else { throw CancellationError() }
                try await authorizeCoordinatorPermissions(authorize)
            },
        )
        try await authorizeCoordinatorPermissions(authorize)
    }
}

private extension IsolatedOrchestrationRuntime {
    func authorizeCoordinatorPermissions(_ authorize: (@Sendable () async throws -> Void)?) async throws {
        guard !stopped else {
            coordinatorPermissionLog.error("permission stage rejected: isolated runtime stopped")
            throw OrchestrationError.permissionUpdateUnsupported
        }
        try await authorize?()
        try Task.checkCancellation()
        guard !stopped else { throw OrchestrationError.permissionChanged }
    }
}
