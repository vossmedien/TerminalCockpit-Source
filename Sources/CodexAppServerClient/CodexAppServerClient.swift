import CodexAppServerProtocol
import CodexRuntime
import Darwin
import Foundation

/// One initialized, profile-scoped Codex app-server connection.
public actor CodexAppServerClient {
    /// A long native thread can exceed 16 MiB in one server frame; retain a finite transport ceiling.
    public static let defaultMaximumFrameBytes = 32 * 1024 * 1024

    private let executableURL: URL?
    private let expectedExecutableIdentity: CodexExecutableIdentity?
    private let profile: CodexRuntimeProfile?
    let process = Process()
    let inputPipe = Pipe()
    var inputWriter: AppServerInputWriter?
    let outputPipe: Pipe
    let notificationInbox = AppServerNotificationInbox()
    let outputReader: AppServerOutputReader
    var accumulator: LineAccumulator
    var outputReadTask: Task<Void, Never>?
    var pending: [Int: PendingAppServerRequest] = [:]
    var nextID = 1
    var initialized = false
    var stopping = false
    var processWasLaunched = false
    var terminationDrainTask: Task<Void, Never>?
    var terminationDrainGeneration = 0
    let terminationDrainReadProgress: TerminationDrainReadProgress
    var terminatedProcessStatus: Int32?
    var outputDidReachEOF = false
    var launchedProcessTree: NativeProcessSleepProof?
    var stopTask: Task<Bool, Never>?
    var onlyReadOnlyRequests = true
    var terminalFailure: CodexAppServerError?
    var threadItemsUnsupported = false
    let maximumFrameBytes: Int
    var webSocketSession: URLSession?
    var webSocketTask: URLSessionWebSocketTask?
    var webSocketWriter: AppServerWebSocketWriter?
    var webSocketReceiveTask: Task<Void, Never>?

    public private(set) var initialization: InitializeResult?

    /// A terminal transport failure cannot recover on this connection. Initialization is not a failure.
    public var isTerminal: Bool {
        terminalFailure != nil
    }

    public init(
        executableURL: URL,
        profile: CodexRuntimeProfile,
        expectedExecutableIdentity: CodexExecutableIdentity? = nil,
        maximumFrameBytes: Int = CodexAppServerClient.defaultMaximumFrameBytes,
    ) {
        let outputPipe = Pipe()
        let terminationDrainReadProgress = TerminationDrainReadProgress()
        self.outputPipe = outputPipe
        self.terminationDrainReadProgress = terminationDrainReadProgress
        outputReader = AppServerOutputReader(
            handle: outputPipe.fileHandleForReading,
            progress: terminationDrainReadProgress,
        )
        self.executableURL = executableURL
        self.expectedExecutableIdentity = expectedExecutableIdentity
        self.profile = profile
        self.maximumFrameBytes = maximumFrameBytes
        accumulator = LineAccumulator(maximumFrameBytes: maximumFrameBytes)
    }

    init(remoteMaximumFrameBytes maximumFrameBytes: Int) {
        let outputPipe = Pipe()
        let progress = TerminationDrainReadProgress()
        self.outputPipe = outputPipe
        terminationDrainReadProgress = progress
        outputReader = AppServerOutputReader(handle: outputPipe.fileHandleForReading, progress: progress)
        executableURL = nil
        expectedExecutableIdentity = nil
        profile = nil
        self.maximumFrameBytes = maximumFrameBytes
        accumulator = LineAccumulator(maximumFrameBytes: maximumFrameBytes)
    }

    public static func connect(
        executableURL: URL,
        profile: CodexRuntimeProfile,
        clientInfo: AppServerClientInfo,
        capabilities: InitializeCapabilities = .init(),
        expectedExecutableIdentity: CodexExecutableIdentity? = nil,
        maximumFrameBytes: Int = CodexAppServerClient.defaultMaximumFrameBytes,
        localSpawnCallbacks: CodexLocalSpawnCallbacks? = nil,
    ) async throws -> CodexAppServerClient {
        let client = CodexAppServerClient(
            executableURL: executableURL,
            profile: profile,
            expectedExecutableIdentity: expectedExecutableIdentity,
            maximumFrameBytes: maximumFrameBytes,
        )
        do {
            try await client.launch(
                clientInfo: clientInfo, capabilities: capabilities, localSpawnCallbacks: localSpawnCallbacks,
            )
            return client
        } catch {
            let stopped = await client.stop()
            if !stopped, error as? CodexAppServerError == .transportClosed(1) {
                // The adapter retries this one initial-exit error; unknown cleanup cannot grant it.
                throw CodexAppServerError.processLaunch("local_process_tree_stop_unconfirmed")
            }
            throw error
        }
    }

    @discardableResult
    public func stop() async -> Bool {
        if let stopTask {
            return await stopTask.value
        }
        stopping = true
        let task = Task { await self.finishStop() }
        stopTask = task
        return await task.value
    }

    private func finishStop() async -> Bool {
        terminationDrainTask?.cancel()
        terminationDrainTask = nil
        outputDidReachEOF = false
        outputReadTask?.cancel()
        outputReadTask = nil
        shutdownRemoteTransport()
        let stopped: Bool = if processWasLaunched {
            await launchedProcessTree?.stopLaunchedProcess() ?? false
        } else {
            true
        }
        // Do not deliver EOF before the owned tree is bound/stopped: the root can otherwise
        // exit and reparent MCP helpers before they can be inventoried.
        inputWriter?.close()
        outputReader.close()
        try? outputPipe.fileHandleForReading.close()
        try? inputPipe.fileHandleForWriting.close()
        let status = processWasLaunched && !process.isRunning ? process.terminationStatus : nil
        let failure = terminalFailure ?? CodexAppServerError.transportClosed(status)
        terminalFailure = failure
        initialized = false
        failPending(with: failure)
        await notificationInbox.resolveAll(with: false)
        return stopped
    }

    public func request<Result: Decodable & Sendable>(
        method: String,
        params: some Encodable & Sendable,
        as type: Result.Type,
        timeout: Duration = .seconds(30),
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> Result {
        if let terminalFailure {
            throw terminalFailure
        }
        guard initialized else { throw CodexAppServerError.notInitialized }
        let json = try JSONValue.wrapping(params)
        bindLaunchedProcessTree(before: method, params: json)
        let value = try await sendRequest(method: method, params: json, timeout: timeout, authorize: authorize)
        return try value.decode(type)
    }

    public func request<Result: Decodable & Sendable>(
        method: String,
        as type: Result.Type,
        timeout: Duration = .seconds(30),
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> Result {
        if let terminalFailure {
            throw terminalFailure
        }
        guard initialized else { throw CodexAppServerError.notInitialized }
        bindLaunchedProcessTree(before: method)
        let value = try await sendRequest(method: method, params: nil, timeout: timeout, authorize: authorize)
        return try value.decode(type)
    }
}

extension CodexAppServerClient {
    func launch(
        clientInfo: AppServerClientInfo, capabilities: InitializeCapabilities,
        localSpawnCallbacks: CodexLocalSpawnCallbacks? = nil,
    ) async throws {
        guard let profile, let executableURL else {
            throw CodexAppServerError.processLaunch("missing_local_runtime")
        }
        try profile.prepare()
        configureProcess(executableURL: executableURL, profile: profile)
        installReaders()

        try expectedExecutableIdentity?.validate(executableURL)
        // The caller owns the exact reservation; no await separates its ACK from the actual spawn.
        try localSpawnCallbacks?.begin()
        do {
            try process.run()
            processWasLaunched = true
            guard let processIdentity = AppServerProcessIdentity.capture(process.processIdentifier) else {
                throw CodexAppServerError.processLaunch("process_identity_unavailable")
            }
            launchedProcessTree = NativeProcessSleepProof.captureLaunchedProcess(
                processIdentifier: process.processIdentifier,
            )
            guard AppServerProcessIdentity.capture(process.processIdentifier) == processIdentity else {
                launchedProcessTree = nil
                throw CodexAppServerError.processLaunch("process_identity_changed")
            }
            inputWriter = try AppServerInputWriter(handle: inputPipe.fileHandleForWriting)
        } catch {
            try localSpawnCallbacks?.finish()
            throw CodexAppServerError.processLaunch(error.localizedDescription)
        }
        // A missing finish ACK propagates unchanged; neither begin nor finish is retried here.
        try localSpawnCallbacks?.finish()

        try await initializeConnection(clientInfo: clientInfo, capabilities: capabilities)
    }

    func initializeConnection(
        clientInfo: AppServerClientInfo,
        capabilities: InitializeCapabilities,
    ) async throws {
        let params = InitializeParams(clientInfo: clientInfo, capabilities: capabilities)
        let raw = try JSONValue.wrapping(params)
        let value = try await sendRequest(method: "initialize", params: raw, timeout: .seconds(15))
        initialization = try value.decode(InitializeResult.self)
        try await send(JSONRPCNotification(method: "initialized", params: .object([:])))
        initialized = true
    }

    func configureProcess(executableURL: URL, profile: CodexRuntimeProfile) {
        process.executableURL = executableURL
        process.arguments = ["app-server"] + profile.arguments + ["--listen", "stdio://"]
        process.currentDirectoryURL = profile.homeDirectory
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        #if DEBUG
            process.standardError = FileHandle.standardError
        #else
            process.standardError = FileHandle.nullDevice
        #endif

        var environment = ProcessInfo.processInfo.environment
        profile.environment.forEach { environment[$0.key] = $0.value }
        process.environment = environment
        process.terminationHandler = { [weak self] process in
            Task { await self?.processTerminated(status: process.terminationStatus) }
        }
    }
}
