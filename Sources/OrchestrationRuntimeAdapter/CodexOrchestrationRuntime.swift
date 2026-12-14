import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature

struct OrchestrationConnection: Sendable {
    let profile: CodexOrchestrationProfile
    let server: CodexManagedAppServer
    let endpoint: CodexManagedServerEndpoint
    let client: CodexAppServerClient
    var eventTask: Task<Void, Never>?
}

struct OrchestrationConnectionSeed: Sendable {
    let profile: CodexOrchestrationProfile
    let server: CodexManagedAppServer
    let endpoint: CodexManagedServerEndpoint
    let client: CodexAppServerClient
}

struct OrchestrationConnectionStartup {
    let id: UUID
    let generation: UInt64
    let profile: CodexOrchestrationProfile
    let stopsServerOnFailure: Bool
    let task: Task<OrchestrationConnectionSeed, Error>
}

struct OrchestrationOwnedServer {
    let profile: CodexOrchestrationProfile
    let server: CodexManagedAppServer
}

struct EvaluationKey: Hashable, Sendable {
    let accountID: AccountID
    let threadID: String
    let turnID: String
}

struct ObservedSubagentKey: Hashable, Sendable {
    let accountID: AccountID
    let threadID: String
}

struct EvaluationCompletion: Sendable {
    let status: String
    let finalText: String?
    let tokensUsed: Int?
    var usage: TokenUsage?
    var model: String?
    var failure: OrchestrationError?
}

struct EvaluationWaiter {
    let id: UUID
    let continuation: CheckedContinuation<EvaluationCompletion?, Never>
    let timeout: Task<Void, Never>
}

public actor CodexOrchestrationRuntime: OrchestrationRuntime, OrchestrationSessionConnecting {
    public nonisolated let neutralDirectory: URL
    let evaluationIsEphemeral: Bool
    let persistenceScope: String?
    let persistentServerHost: (any CodexServerProcessHosting)?
    let persistNewSessionServer: @Sendable () -> Bool
    let profileProvider: @Sendable (AccountID) async throws -> CodexOrchestrationProfile
    var localSpawnAdmission: OrchestrationLocalSpawnAdmission?
    var persistentHostStartAdmission: OrchestrationHostStartAdmission?
    var connections: [AccountID: OrchestrationConnection] = [:]
    var ownedServers: [AccountID: OrchestrationOwnedServer] = [:]
    var startups: [AccountID: OrchestrationConnectionStartup] = [:]
    var startupWaiters: [UUID: Int] = [:]
    var attachedContexts: [OrchestrationSessionIdentity: OrchestrationSessionContext] = [:]
    var observedSubagentParents: [ObservedSubagentKey: String] = [:]
    var evaluationThreads: [AccountID: String] = [:]
    var coordinatorPermissionSelections: [AccountID: CoordinatorPermissionSelection] = [:]
    var evaluationInProgress = false
    var currentEvaluation: EvaluationKey?
    var compaction: CoordinatorCompaction?
    var contextUsage: [String: CoordinatorContextUsage] = [:]
    var completionCache: [EvaluationKey: EvaluationCompletion] = [:]
    var finalTextCache: [EvaluationKey: String] = [:]
    var tokenTotals: [String: Int] = [:]
    /// Cumulative breakdown per coordinator thread, cached input apart.
    var tokenBreakdowns: [String: TokenUsage] = [:]
    /// The model answering in a coordinator thread: the thread's, the turn's override or a reroute.
    var evaluationModels: [String: String] = [:]
    var evaluationWaiters: [EvaluationKey: EvaluationWaiter] = [:]
    var reportedOverflow: [AccountID: UInt64] = [:]
    var eventSubscribers: [UUID: AsyncStream<OrchestrationRuntimeEvent>.Continuation] = [:]
    var pendingSubscriberResync: Set<AccountID> = []
    var lifecycleGeneration: UInt64 = 0
    var isShutDown = false
    var sleepClaim: UUID?

    public init(
        neutralDirectory: URL,
        evaluationIsEphemeral: Bool = false,
        persistenceScope: String? = nil,
        persistentServerHost: (any CodexServerProcessHosting)? = nil,
        persistNewSessionServer: @escaping @Sendable () -> Bool = { true },
        localSpawnAdmission: OrchestrationLocalSpawnAdmission? = nil,
        persistentHostStartAdmission: OrchestrationHostStartAdmission? = nil,
        profileProvider: @escaping @Sendable (AccountID) async throws -> CodexOrchestrationProfile,
    ) {
        self.evaluationIsEphemeral = evaluationIsEphemeral
        self.persistenceScope = persistenceScope
        self.persistentServerHost = persistentServerHost
        self.persistNewSessionServer = persistNewSessionServer
        self.localSpawnAdmission = localSpawnAdmission
        self.persistentHostStartAdmission = persistentHostStartAdmission
        self.neutralDirectory = neutralDirectory.standardizedFileURL
        self.profileProvider = profileProvider
    }

    public func endpoint(accountID: AccountID) async throws -> CodexManagedServerEndpoint {
        try await connection(for: accountID).endpoint
    }

    public func terminalConnection(accountID: AccountID) async throws -> OrchestrationTerminalConnection {
        let connection = try await connection(for: accountID)
        let endpoint = connection.endpoint
        return OrchestrationTerminalConnection(
            arguments: endpoint.arguments,
            environment: endpoint.environment,
            runtimeIdentifier: endpoint.runtimeIdentifier,
            preservesSessionOnDetach: connection.server.isPersistent,
        )
    }

    public func attach(context: OrchestrationSessionContext) async throws -> OrchestrationSessionContext {
        try await attach(context: context, authorize: {})
    }

    public func attach(
        context: OrchestrationSessionContext, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionContext {
        let generation = try await authorizeAttachment(authorize)
        guard let threadID = context.identity.threadID, !threadID.isEmpty else {
            throw OrchestrationError.notManaged
        }
        let accountID = context.identity.accountID
        let connection = try await connection(for: accountID)
        guard evaluationThreads[accountID] != threadID,
              !attachedContexts.keys.contains(where: {
                  $0.accountID == accountID && $0.threadID == threadID && $0.sessionID != context.identity.sessionID
              })
        else { throw OrchestrationError.notManaged }
        if let attached = attachedContexts.values.first(where: {
            $0.identity.accountID == accountID && $0.identity.sessionID == context.identity.sessionID
                && $0.identity.threadID == threadID
        }) {
            // The interactive TUI can exit while its server-owned goal turn keeps
            // running. Allow that same Cockpit session to reconnect with exactly
            // the reviewed configuration; the app-server remains the authority.
            guard Self.sameConfiguration(attached, context) else {
                throw OrchestrationError.permissionChanged
            }
            // Restricted leads need fresh native permission echoes on every reattachment.
            if !Self.isCoordinationConfiguration(context) {
                return attached
            }
        }
        let stored = try await connection.client.readThread(id: threadID, includeTurns: false).thread
        guard stored.id == threadID else {
            throw OrchestrationError.notManaged
        }
        try await validateAccountForResume(connection, accountID: accountID)
        let resumed = try await resumeThreadForAttachment(
            context, stored: stored, connection: connection, authorize: authorize,
        )
        try await authorize()
        let configurationConfirmed = try await confirmCoordinationAttachment(
            context, stored: stored, connection: connection,
        )
        let attached = Self.attachedContext(
            context, resumed: resumed, runtimeIdentifier: connection.endpoint.runtimeIdentifier,
            configurationApplied: configurationConfirmed,
        )
        return try installSleepSafeAttachment(attached, generation: generation, connection: connection)
    }

    public func models(accountID: AccountID) async throws -> [CodexModelOption] {
        let client = try await connection(for: accountID).client
        var cursor: String?
        var result: [CodexModelOption] = []
        repeat {
            let page = try await client.listModels(cursor: cursor, limit: 100, includeHidden: false)
            result += page.data.map(Self.modelOption)
            cursor = page.nextCursor
        } while cursor != nil
        return result
    }

    public func events() async -> AsyncStream<OrchestrationRuntimeEvent> {
        let subscriberID = UUID()
        let pair = AsyncStream<OrchestrationRuntimeEvent>.makeStream(bufferingPolicy: .bufferingNewest(128))
        guard !isShutDown else {
            pair.continuation.finish()
            return pair.stream
        }
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeEventSubscriber(subscriberID) }
        }
        eventSubscribers[subscriberID] = pair.continuation
        for accountID in Array(pendingSubscriberResync) {
            if case .enqueued = pair.continuation.yield(.resyncRequired(accountID: accountID)) {
                pendingSubscriberResync.remove(accountID)
            }
        }
        return pair.stream
    }
}

extension CodexOrchestrationRuntime {
    static func modelOption(_ descriptor: ModelDescriptor) -> CodexModelOption {
        CodexModelOption(
            id: descriptor.id, model: descriptor.model, displayName: descriptor.displayName,
            description: descriptor.description, hidden: descriptor.hidden, isDefault: descriptor.isDefault,
            defaultReasoningEffort: descriptor.defaultReasoningEffort,
            reasoningOptions: descriptor.supportedReasoningEfforts.map {
                CodexReasoningOption(effort: $0.reasoningEffort, description: $0.description)
            },
            availabilityMessage: descriptor.availabilityNux?.message,
            upgrade: descriptor.upgradeInfo.map {
                CodexModelUpgrade(
                    model: $0.model, copy: $0.upgradeCopy,
                    migrationMarkdown: $0.migrationMarkdown, link: $0.modelLink,
                )
            } ?? descriptor.upgrade.map { CodexModelUpgrade(model: $0, copy: nil, migrationMarkdown: nil, link: nil) },
        )
    }

    func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func backendConfiguration(_ data: Data?) throws -> [String: JSONValue]? {
        guard let data else { return nil }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              let object = value.objectValue
        else { throw OrchestrationError.permissionChanged }
        return object
    }

    static func sandboxResponseType(_ mode: CodexSandboxMode) -> String {
        switch mode {
        case .readOnly: "readOnly"
        case .workspaceWrite: "workspaceWrite"
        case .fullAccess: "dangerFullAccess"
        }
    }

    static func sameConfiguration(
        _ lhs: OrchestrationSessionContext,
        _ rhs: OrchestrationSessionContext,
    ) -> Bool {
        lhs.model == rhs.model
            && lhs.permissions == rhs.permissions
            && CodexConfigurationJSON.matches(lhs.backendConfiguration, rhs.backendConfiguration)
            && lhs.workingDirectory.standardizedFileURL == rhs.workingDirectory.standardizedFileURL
    }
}
