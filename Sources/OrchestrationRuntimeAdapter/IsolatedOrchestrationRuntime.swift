import CodexAPI
import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature

/// Each session keeps approvals in its app-server; the coordinator's separate server never hosts a worker thread.
public actor IsolatedOrchestrationRuntime: OrchestrationRuntime, OrchestrationSessionConnecting,
    OrchestrationSessionTerminating,
    OrchestrationSubagentTranscriptReading, OrchestrationSubagentInterrupting, OrchestrationTurnInterrupting,
    OrchestrationTurnResponseReading, OrchestrationCoordinatorHistoryBinding {
    public nonisolated let neutralDirectory: URL

    struct SessionKey: Hashable, Sendable {
        let accountID: AccountID
        let sessionID: SessionID
    }

    struct ThreadKey: Hashable, Sendable {
        let accountID: AccountID
        let threadID: String
    }

    let profileResolver: CodexHistoryProfileResolver
    var historyAccounts: [SessionKey: AccountID] = [:]
    let persistentServerHost: (any CodexServerProcessHosting)?
    private let persistNewSessionServer: @Sendable () -> Bool
    /// Replace the single-use coordinator after closing its native writer for an account transfer.
    var coordinator: CodexOrchestrationRuntime
    /// The previous writer stays reachable until its explicit stop succeeds or a later retry owns it.
    var retiringCoordinator: RetiringCoordinator?
    let coordinatorFactory: @Sendable (OrchestrationLocalSpawnAdmission?) -> CodexOrchestrationRuntime
    var localSpawnAdmission: OrchestrationLocalSpawnAdmission?
    var persistentHostStartAdmission: OrchestrationHostStartAdmission?
    let claudeCoordinator: ClaudeCoordinatorEvaluator
    let openCodeCoordinator: OpenCodeCoordinatorEvaluator
    var sessions: [SessionKey: CodexOrchestrationRuntime] = [:]
    var attachedThreads: [ThreadKey: SessionKey] = [:]
    var watchers: [SessionKey: Task<Void, Never>] = [:]
    private var subscribers: [UUID: AsyncStream<OrchestrationRuntimeEvent>.Continuation] = [:]
    var stopped = false

    public init(
        neutralDirectory: URL,
        persistentServerHost: (any CodexServerProcessHosting)? = nil,
        persistNewSessionServer: @escaping @Sendable () -> Bool = { true },
        profileProvider: @escaping @Sendable (AccountID) async throws -> CodexOrchestrationProfile,
        historyProfileProvider: (@Sendable (AccountID, AccountID) async throws -> CodexOrchestrationProfile)? = nil,
        coordinatorFactory: (@Sendable () -> CodexOrchestrationRuntime)? = nil,
        claudeConfiguration: @escaping @Sendable () async throws -> URL? = { nil },
        claudeReadAccess: @escaping @Sendable () async -> ClaudeCoordinatorReadAccess? = { nil },
        openCodeHome: @escaping @Sendable () -> URL? = { nil },
    ) {
        self.neutralDirectory = neutralDirectory.standardizedFileURL
        let resolver = CodexHistoryProfileResolver(provider: profileProvider, historyProvider: historyProfileProvider)
        profileResolver = resolver
        self.persistentServerHost = persistentServerHost
        self.persistNewSessionServer = persistNewSessionServer
        let createCoordinator: @Sendable (OrchestrationLocalSpawnAdmission?) -> CodexOrchestrationRuntime = { factory in
            coordinatorFactory?() ?? Self.makeCoordinator(
                neutralDirectory: neutralDirectory, resolver: resolver, localSpawnAdmission: factory,
            )
        }
        self.coordinatorFactory = createCoordinator
        coordinator = createCoordinator(nil)
        claudeCoordinator = ClaudeCoordinatorEvaluator(
            neutralDirectory: neutralDirectory.appending(path: "claude-coordinator"),
            resolveConfiguration: claudeConfiguration, readAccess: claudeReadAccess,
        )
        openCodeCoordinator = OpenCodeCoordinatorEvaluator(
            neutralDirectory: neutralDirectory.appending(path: "opencode-coordinator"),
            home: openCodeHome,
        )
    }

    public func terminalConnection(accountID: AccountID) async throws -> OrchestrationTerminalConnection {
        try await coordinator.terminalConnection(accountID: accountID)
    }

    public func terminalConnection(
        accountID: AccountID, sessionID: SessionID,
    ) async throws -> OrchestrationTerminalConnection {
        try await runtime(for: .init(accountID: accountID, sessionID: sessionID))
            .terminalConnection(accountID: accountID)
    }

    public func attach(context: OrchestrationSessionContext) async throws -> OrchestrationSessionContext {
        try await attach(context: context, authorize: {})
    }

    public func attach(
        context: OrchestrationSessionContext, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionContext {
        try await authorize()
        guard let threadID = context.identity.threadID else { throw OrchestrationError.notManaged }
        let key = key(for: context.identity)
        let threadKey = ThreadKey(accountID: historyAccounts[key] ?? key.accountID, threadID: threadID)
        guard attachedThreads[threadKey].map({ $0 == key }) ?? true else {
            throw OrchestrationError.notManaged
        }
        attachedThreads[threadKey] = key
        return try await runtime(for: key).attach(context: context, authorize: authorize)
    }

    public func updateModel(
        for context: OrchestrationSessionContext,
        to selection: OrchestrationModelSelection,
        interruptActiveTurn: Bool,
    ) async throws -> OrchestrationSessionContext {
        try await updateModel(for: context, to: selection, interruptActiveTurn: interruptActiveTurn, authorize: nil)
    }

    public func snapshot(for context: OrchestrationSessionContext) async throws -> OrchestrationRuntimeSnapshot {
        try await existingRuntime(for: context.identity).snapshot(for: context)
    }

    public func deliver(
        _ decision: OrchestrationDecision,
        expected: OrchestrationRuntimeSnapshot,
        model: OrchestrationModelSelection?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        try await existingRuntime(for: decision.target).deliver(
            decision, expected: expected, model: model, authorize: authorize,
        )
    }

    public func deliver(
        _ decision: OrchestrationDecision,
        expected: OrchestrationRuntimeSnapshot,
        model: OrchestrationModelSelection?,
        prepareTransport: @escaping @Sendable (OrchestrationDeliveryTarget) async throws -> Void,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        try await existingRuntime(for: decision.target).deliver(
            decision, expected: expected, model: model,
            prepareTransport: prepareTransport, authorize: authorize,
        )
    }

    public func reconcile(
        _ decision: OrchestrationDecision,
        for context: OrchestrationSessionContext,
    ) async throws -> OrchestrationDeliveryReceipt? {
        try await existingRuntime(for: context.identity).reconcile(decision, for: context)
    }

    public func subagentTranscript(
        for context: OrchestrationSessionContext, childThreadID: String,
    ) async throws -> OrchestrationSubagentTranscript {
        try await existingRuntime(for: context.identity).subagentTranscript(for: context, childThreadID: childThreadID)
    }

    public func interruptSubagent(
        for context: OrchestrationSessionContext, childThreadID: String,
    ) async throws -> Bool {
        try await existingRuntime(for: context.identity).interruptSubagent(
            for: context, childThreadID: childThreadID,
        )
    }

    public func interruptActiveTurn(
        for context: OrchestrationSessionContext, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try await existingRuntime(for: context.identity).interruptActiveTurn(for: context, authorize: authorize)
    }

    public func turnResponse(
        for context: OrchestrationSessionContext, turnID: String, marker: String,
    ) async throws -> OrchestrationTurnResponse? {
        try await existingRuntime(for: context.identity).turnResponse(for: context, turnID: turnID, marker: marker)
    }

    public func events() async -> AsyncStream<OrchestrationRuntimeEvent> {
        let id = UUID()
        let pair = AsyncStream<OrchestrationRuntimeEvent>.makeStream(bufferingPolicy: .bufferingNewest(128))
        guard !stopped else {
            pair.continuation.finish()
            return pair.stream
        }
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        subscribers[id] = pair.continuation
        for key in sessions.keys {
            pair.continuation.yield(.resyncRequired(accountID: key.accountID))
        }
        return pair.stream
    }

    func existingRuntime(for identity: OrchestrationSessionIdentity) throws -> CodexOrchestrationRuntime {
        guard !stopped, let runtime = sessions[key(for: identity)] else { throw OrchestrationError.notManaged }
        return runtime
    }

    func runtime(for key: SessionKey) throws -> CodexOrchestrationRuntime {
        guard !stopped else { throw OrchestrationError.unavailable }
        if let runtime = sessions[key] {
            return runtime
        }
        let history = historyAccounts[key] ?? key.accountID
        let resolver = profileResolver
        let runtime = CodexOrchestrationRuntime(
            neutralDirectory: neutralDirectory,
            persistenceScope: "\(key.accountID.rawValue.uuidString)/\(key.sessionID.rawValue.uuidString)",
            persistentServerHost: persistentServerHost, persistNewSessionServer: persistNewSessionServer,
            localSpawnAdmission: localSpawnAdmission,
            persistentHostStartAdmission: persistentHostStartAdmission,
            profileProvider: {
                let source = try await resolver.profile(accountID: $0, historyAccountID: history)
                return Self.sessionBoundDelegationProfile(source, sessionID: key.sessionID)
            },
        )
        sessions[key] = runtime
        watchers[key] = Task { [weak self] in
            let events = await runtime.events()
            for await event in events {
                guard !Task.isCancelled else { break }
                await self?.emit(event)
            }
        }
        return runtime
    }

    private func emit(_ event: OrchestrationRuntimeEvent) {
        for continuation in subscribers.values {
            continuation.yield(event)
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }
}

extension IsolatedOrchestrationRuntime {
    static func makeCoordinator(
        neutralDirectory: URL, resolver: CodexHistoryProfileResolver,
        localSpawnAdmission: OrchestrationLocalSpawnAdmission? = nil,
    ) -> CodexOrchestrationRuntime {
        let sourceID = UUID()
        return CodexOrchestrationRuntime(
            neutralDirectory: neutralDirectory,
            localSpawnAdmission: localSpawnAdmission,
            profileProvider: {
                let source = try await resolver.coordinatorProfile(accountID: $0)
                return Self.coordinatorBoundDelegationProfile(source, sourceID: sourceID)
            },
        )
    }

    func ownsPermissionWriter(_ identity: OrchestrationSessionIdentity) -> Bool {
        guard !stopped, let threadID = identity.threadID else { return false }
        let key = key(for: identity)
        return attachedThreads[.init(accountID: historyAccounts[key] ?? key.accountID, threadID: threadID)] == key
    }
}

public extension IsolatedOrchestrationRuntime {
    func shutdown() async {
        guard !stopped else { return }
        stopped = true
        watchers.values.forEach { $0.cancel() }
        watchers.removeAll()
        let active = Array(sessions.values)
        sessions.removeAll()
        historyAccounts.removeAll()
        attachedThreads.removeAll()
        subscribers.values.forEach { $0.finish() }
        subscribers.removeAll()
        for runtime in active {
            await runtime.shutdown()
        }
        let retiring = retiringCoordinator?.runtime
        retiringCoordinator = nil
        await coordinator.shutdown()
        if let retiring, retiring !== coordinator {
            await retiring.shutdown()
        }
    }

    func updateFastMode(for context: OrchestrationSessionContext, enabled: Bool) async throws {
        guard let threadID = context.identity.threadID else { throw OrchestrationError.notManaged }
        let key = key(for: context.identity)
        guard attachedThreads[.init(accountID: historyAccounts[key] ?? key.accountID, threadID: threadID)] == key else {
            throw OrchestrationError.notManaged
        }
        try await existingRuntime(for: context.identity).updateFastMode(for: context, enabled: enabled)
    }
}
