import Foundation

struct RelayCallbacks: Sendable {
    let onOpen: @MainActor @Sendable () -> Void
    let onClose: @MainActor @Sendable () -> Void
    let onText: @MainActor @Sendable (String) -> Void
    let onState: @MainActor @Sendable (LeitstandRelayConnection.State) -> Void
}

struct RelayEnvironment: Sendable {
    var makeSocket: RelaySocketFactory
    var sleep: RelaySleep
    /// Monotonic seconds.
    var now: @Sendable () -> TimeInterval
    /// Fraction in 0...1 of the 20 % jitter budget.
    var jitter: @Sendable () -> Double
}

/// Connect loop: token, handshake, receive and ping, backoff. All state lives on this actor.
actor RelayEngine {
    static let backoff: [TimeInterval] = [1, 2, 5, 10, 30]
    static let stableAfter: TimeInterval = 30
    static let pingInterval: TimeInterval = 25
    static let maximumTextBytes = 4 * 1024 * 1024
    /// Parked wait for `.missingToken`; ends only through `reconnectNow()` or `stop()`.
    private static let parked: TimeInterval = 1e9

    private let url: URL
    private let token: @Sendable () async -> String?
    private let callbacks: RelayCallbacks
    private let environment: RelayEnvironment

    private var generation = 0
    private var state = LeitstandRelayConnection.State.stopped
    private var loop: Task<Void, Never>?
    private var waiter: Task<Void, Never>?
    private var socket: (any RelaySocket)?
    private var openSocket: (any RelaySocket)?
    private var failures = 0
    private var skipWait = false

    init(
        url: URL, token: @escaping @Sendable () async -> String?,
        callbacks: RelayCallbacks, environment: RelayEnvironment,
    ) {
        self.url = url
        self.token = token
        self.callbacks = callbacks
        self.environment = environment
    }

    var currentState: LeitstandRelayConnection.State {
        state
    }

    func start() {
        guard loop == nil else { return }
        generation += 1
        failures = 0
        skipWait = false
        let current = generation
        loop = Task { await self.run(current) }
    }

    func stop() async {
        generation += 1
        loop?.cancel()
        loop = nil
        waiter?.cancel()
        socket?.cancel()
        await publish(.stopped)
    }

    func reconnectNow() {
        guard loop != nil else { return start() }
        failures = 0
        skipWait = true
        waiter?.cancel()
        socket?.cancel()
    }

    func send(_ text: String) async throws {
        guard let openSocket else { throw RelayError.notOpen }
        try await openSocket.send(text)
    }

    private func publish(_ next: LeitstandRelayConnection.State) async {
        guard next != state else { return }
        state = next
        await callbacks.onState(next)
    }

    private func isCurrent(_ current: Int) -> Bool {
        current == generation && !Task.isCancelled
    }

    private func run(_ current: Int) async {
        while isCurrent(current) {
            guard let bearer = await token(), !bearer.isEmpty else {
                guard isCurrent(current) else { return }
                await publish(.missingToken)
                await wait(Self.parked)
                continue
            }
            guard isCurrent(current) else { return }
            await publish(.connecting)
            let outcome = await connect(bearer: bearer, current: current)
            guard isCurrent(current) else { return }
            await scheduleRetry(after: outcome)
        }
    }

    private struct Outcome {
        var rejected: Bool
        var openedFor: TimeInterval?
    }

    private func connect(bearer: String, current: Int) async -> Outcome {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        let newSocket = environment.makeSocket(request)
        socket = newSocket
        defer {
            socket = nil
            openSocket = nil
            newSocket.cancel()
        }
        do {
            try await newSocket.awaitOpen()
        } catch {
            return Outcome(rejected: (error as? RelayError) == .rejected, openedFor: nil)
        }
        guard isCurrent(current) else { return Outcome(rejected: false, openedFor: nil) }
        openSocket = newSocket
        let openedAt = environment.now()
        await publish(.open)
        await callbacks.onOpen()
        await pump(newSocket)
        openSocket = nil
        await callbacks.onClose()
        return Outcome(rejected: false, openedFor: environment.now() - openedAt)
    }

    /// Runs receive and ping side by side until either ends; the socket is cancelled to unblock the other.
    private func pump(_ pumped: any RelaySocket) async {
        let onText = callbacks.onText
        let sleep = environment.sleep
        await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while true {
                    guard case let .text(text) = try await pumped.receive(),
                          text.utf8.count <= Self.maximumTextBytes else { continue }
                    await onText(text)
                }
            }
            group.addTask {
                while true {
                    try await sleep(Self.pingInterval)
                    try await pumped.ping()
                }
            }
            _ = try? await group.next()
            pumped.cancel()
            group.cancelAll()
        }
    }

    private func scheduleRetry(after outcome: Outcome) async {
        if let openedFor = outcome.openedFor, openedFor >= Self.stableAfter {
            failures = 0
        }
        if skipWait {
            skipWait = false
            return
        }
        let base = outcome.rejected ? Self.backoff[Self.backoff.count - 1] : Self.backoff[min(
            failures,
            Self.backoff.count - 1,
        )]
        failures += 1
        let delay = base * (1 + 0.2 * min(max(environment.jitter(), 0), 1))
        await publish(outcome.rejected ? .rejected : .waiting(retryIn: delay))
        await wait(delay)
    }

    private func wait(_ seconds: TimeInterval) async {
        let sleep = environment.sleep
        let sleeper = Task<Void, Never> { try? await sleep(seconds) }
        waiter = sleeper
        await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
        waiter = nil
    }
}
