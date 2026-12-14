import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import Foundation

public actor AppServerSessionSource: CodexAccountAuthenticating, CodexSessionCommanding, CodexSessionSource,
    CodexUsageReading {
    public nonisolated let account: CodexAccountDescriptor
    public nonisolated let runtime: CodexAccountRuntimeDescriptor

    var executableURL: URL
    let profile: CodexRuntimeProfile
    let expectedProviderAccountID: String?
    let processExecutor: any CodexProcessExecuting
    var lifecycleRunner: CodexSessionLifecycleCommandRunner
    var client: CodexAppServerClient?
    var connectionTask: Task<CodexAppServerClient, any Error>?
    var connectionFlightID: UUID?
    var readOnlyRecoveryFlight = false
    var connectionGeneration = 0
    var connectionIsStopping = false
    let capabilityCache = CodexRuntimeCapabilityCache()
    let questionRolloutCache = NativeQuestionRolloutCache()
    var nativeQuestionConnections: [String: NativeQuestionConnection] = [:]

    public init(
        account: CodexAccountDescriptor,
        executableURL: URL,
        profile: CodexRuntimeProfile,
        expectedProviderAccountID: String? = nil,
        processExecutor: any CodexProcessExecuting = CodexProcessExecutor(),
    ) {
        self.account = account
        self.executableURL = executableURL
        self.profile = profile
        self.expectedProviderAccountID = expectedProviderAccountID
        self.processExecutor = processExecutor
        lifecycleRunner = CodexSessionLifecycleCommandRunner(
            executableURL: executableURL,
            profile: profile,
            executor: processExecutor,
        )
        runtime = CodexAccountRuntimeDescriptor(
            environment: profile.environment,
            globalArguments: profile.arguments,
        )
    }

    public func listSessions(cursor: String?, archived: Bool, limit: Int) async throws -> CodexSessionPage {
        let result = try await Self.readBoundedSessionPage(cursor: cursor, archived: archived, limit: limit) { params in
            // Oversize invalidates the old transport; the existing connection path replaces it.
            try await self.connection(allowReadOnlyRecovery: true).listThreads(params)
        }
        return CodexSessionPage(
            sessions: result.data.map { map($0, archived: archived) },
            nextCursor: result.nextCursor,
        )
    }

    public func stop() async {
        guard !connectionIsStopping else { return }
        connectionIsStopping = true
        connectionGeneration += 1
        let task = connectionTask
        let cached = client
        connectionTask = nil
        connectionFlightID = nil
        readOnlyRecoveryFlight = false
        client = nil
        defer { connectionIsStopping = false }
        if let task {
            task.cancel()
            if let connectingClient = try? await task.value {
                await connectingClient.stop()
            }
        }
        await cached?.stop()
        let native = Array(nativeQuestionConnections.values)
        nativeQuestionConnections.removeAll()
        for live in native {
            await live.stop()
        }
    }

    /// A handoff target starts here, its terminal only resumes it: a resumed thread keeps the opening
    /// context it was started with, so the standing instruction has to go in now (probed 30.09.2026).
    public func startSession(
        workingDirectory: URL, model: String?, developerInstructions: String? = nil,
    ) async throws -> CodexCreatedSession {
        try await startSession(
            workingDirectory: workingDirectory, model: model, developerInstructions: developerInstructions,
            authorize: {},
        )
    }

    public func startSession(
        workingDirectory: URL, model: String?, developerInstructions: String?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> CodexCreatedSession {
        let instructions = developerInstructions.flatMap { $0.isEmpty ? nil : $0 }
        let result = try await connection().startThread(
            cwd: workingDirectory, model: model, developerInstructions: instructions,
            authorize: authorize,
        )
        return createdSession(result)
    }

    public func sessionsForMaterialization(limit: Int) async throws -> [CodexSessionRecord] {
        try await listSessions(cursor: nil, archived: false, limit: limit).sessions
    }

    public func forkSession(
        threadID: String,
        workingDirectory: URL,
        model: String?,
    ) async throws -> CodexCreatedSession {
        let result = try await connection().forkThread(id: threadID, cwd: workingDirectory, model: model)
        return createdSession(result)
    }

    public func instructionSources(threadID _: String, workingDirectory: URL) async throws -> [String] {
        // A resume would acquire the saved thread's writer before its terminal can attach.
        try await connection().startThread(cwd: workingDirectory, ephemeral: true).instructionSources
    }

    public func renameSession(threadID: String, name: String) async throws {
        try await connection().setThreadName(threadID: threadID, name: name)
    }

    public func archiveSession(threadID: String) async throws {
        try await connection().archiveThread(id: threadID)
    }

    public func unarchiveSession(threadID: String) async throws {
        try await lifecycleRunner.unarchive(threadID: threadID)
    }

    public func interruptActiveTurn(threadID: String) async throws -> Bool {
        try await connection().interruptActiveTurn(threadID: threadID)
    }

    func appServerConnection() async throws -> CodexAppServerClient {
        try await connection()
    }
}

private extension AppServerSessionSource {
    func connection(allowReadOnlyRecovery: Bool = false) async throws -> CodexAppServerClient {
        try Task.checkCancellation()
        guard !connectionIsStopping else { throw CancellationError() }
        let generation = connectionGeneration
        var terminalClient: CodexAppServerClient?
        if let cached = client {
            let terminal = await cached.isTerminal
            guard generation == connectionGeneration, !connectionIsStopping else { throw CancellationError() }
            guard client === cached else { return try await connection(allowReadOnlyRecovery: allowReadOnlyRecovery) }
            guard terminal else { return cached }
            terminalClient = cached
        }
        if let connectionTask, let connectionFlightID {
            guard allowReadOnlyRecovery || !readOnlyRecoveryFlight else {
                throw CodexAppServerError.transportClosed(nil)
            }
            return try await finishConnection(connectionTask, id: connectionFlightID, generation: generation)
        }
        client = nil
        let id = UUID()
        readOnlyRecoveryFlight = allowReadOnlyRecovery && terminalClient != nil
        let task = Task {
            try await connectReplacing(
                terminalClient, id: id, generation: generation, allowReadOnlyRecovery: allowReadOnlyRecovery,
            )
        }
        connectionTask = task
        connectionFlightID = id
        return try await finishConnection(task, id: id, generation: generation)
    }

    func connectReplacing(
        _ terminal: CodexAppServerClient?, id: UUID, generation: Int, allowReadOnlyRecovery: Bool,
    ) async throws -> CodexAppServerClient {
        do {
            if let terminal, await !terminal.stop() {
                guard allowReadOnlyRecovery, await terminal.canReconnectReadOnlyHelper else {
                    throw CodexAppServerError.transportClosed(nil)
                }
            }
            try Task.checkCancellation()
            guard generation == connectionGeneration, !connectionIsStopping else { throw CancellationError() }
            return try await connectWithBoundedRetry()
        } catch {
            // A failed shutdown must not lose the old helper and permit a duplicate launch.
            if generation == connectionGeneration, connectionFlightID == id, client == nil {
                client = terminal
            }
            throw error
        }
    }

    func finishConnection(
        _ task: Task<CodexAppServerClient, any Error>, id: UUID, generation: Int,
    ) async throws -> CodexAppServerClient {
        let connected: CodexAppServerClient
        do {
            connected = try await task.value
        } catch {
            if generation == connectionGeneration, connectionFlightID == id {
                connectionTask = nil
                connectionFlightID = nil
                readOnlyRecoveryFlight = false
            }
            throw error
        }
        guard generation == connectionGeneration, !connectionIsStopping else { throw CancellationError() }
        if connectionFlightID == id {
            client = connected
            connectionTask = nil
            connectionFlightID = nil
            readOnlyRecoveryFlight = false
        } else {
            guard client === connected else { throw CancellationError() }
        }
        try Task.checkCancellation()
        return connected
    }

    func connectWithBoundedRetry() async throws -> CodexAppServerClient {
        for attempt in 0 ..< Self.maximumConnectionAttempts {
            do {
                let connected = try await CodexAppServerClient.connect(
                    executableURL: executableURL,
                    profile: profile,
                    clientInfo: AppServerClientInfo(
                        name: "terminal_cockpit",
                        title: "Terminal Cockpit",
                        version: "0.3.2",
                    ),
                    capabilities: .init(experimentalApi: true),
                )
                try await validateHistoryAccount(connected)
                return connected
            } catch {
                guard attempt + 1 < Self.maximumConnectionAttempts,
                      Self.isRetryableInitialExit(error)
                else { throw error }
                try await Task.sleep(for: .milliseconds(250 * (attempt + 1)))
            }
        }
        throw CodexAppServerError.notInitialized
    }

    static func isRetryableInitialExit(_ error: any Error) -> Bool {
        guard let appServerError = error as? CodexAppServerError,
              case .transportClosed(1) = appServerError
        else { return false }
        return true
    }

    static let maximumConnectionAttempts = 3
}
