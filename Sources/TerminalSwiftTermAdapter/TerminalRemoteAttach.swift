import Darwin
import Foundation
import TerminalAPI
import TerminalHostProtocol

/// What a remote tile's start needs off the main actor (ADR 0063).
struct TerminalRemoteLaunch: Sendable {
    let host: TerminalHostClient
    let site: String
    let persistence: TerminalPersistence
    let configuration: TerminalLaunchConfiguration
    let environment: [String]
    let size: (columns: Int, rows: Int)

    var key: String {
        persistence.key
    }

    /// Exactly one `reopen` or `open`; nothing repeats it, so a key never starts twice.
    func open() throws -> TerminalHostClient.OpenResult {
        if persistence.creationPolicy == .existingProcessOnly {
            guard let existing = try host.reopen(key: key) else {
                throw HostClientError.rejected("session on \(site) is gone")
            }
            return existing
        }
        do {
            return try host.open(
                key: key, executable: configuration.executable.path,
                arguments: configuration.arguments, environment: environment,
                directory: configuration.workingDirectory.path,
                size: size, orphanGrace: persistence.orphanGrace,
            )
        } catch let HostClientError.startWaiting(ticket) {
            // The other Mac queued the start in its own ledger; the next open with this key resumes it.
            throw HostClientError.rejected("\(site) is busy: \(ticket.reason ?? "waiting for resources")")
        }
    }
}

/// One background attach of a remote tile, run by the attach queue (TC#84): connection, control reply
/// and replay transfer never touch the main actor. The tile is this attach's generation: it acts on an
/// outcome only while it still holds this object. A stop meanwhile ends the process in the other Mac's
/// host and no stand-in ever starts.
final class TerminalRemoteAttach: @unchecked Sendable {
    struct Opened: Sendable {
        let result: TerminalHostClient.OpenResult
        let replay: [UInt8]
        /// Until the control reply, and including the replay transfer.
        let control: Duration
        let total: Duration
    }

    enum Outcome: Sendable {
        case opened(Opened)
        case failed(any Error)
        /// The stop's signal reached the host and the process is gone there.
        case stopped(signal: Int32)
    }

    private enum Phase {
        case waiting, opening
        case opened(TerminalHostClient.OpenResult)
        case failed(any Error)
    }

    /// Longest wait of a stop for the process to leave the host. Longer than the lifecycle's own stop, which
    /// so reports its timeout; then the tile ends as after a lost connection instead of staying for good.
    static let stopTimeout: TimeInterval = 10

    let launch: TerminalRemoteLaunch
    private let expectsReattach: Bool
    private let report: @MainActor (TerminalRemoteAttach, Outcome) -> Void
    private let lock = NSLock()
    private var phase = Phase.waiting
    private var stopSignal: Int32?
    /// One worker per attach ends its process, with the latest signal: a second lookup by key could
    /// find the process of the tile's next start.
    private var isEnding = false
    private let settled = DispatchSemaphore(value: 0)
    /// Callers of `finishStart` waiting for the outcome.
    @MainActor var waiters: [CheckedContinuation<Void, any Error>] = []

    @MainActor
    init(
        _ launch: TerminalRemoteLaunch, expectsReattach: Bool,
        report: @escaping @MainActor (TerminalRemoteAttach, Outcome) -> Void,
    ) {
        self.launch = launch
        self.expectsReattach = expectsReattach
        self.report = report
    }

    var isStopping: Bool {
        lock.withLock { stopSignal != nil }
    }

    /// The host's answer once it is known, until then what the admission saw there.
    var reattaches: Bool {
        lock.withLock {
            if case let .opened(result) = phase {
                return result.reattached
            }
            return expectsReattach
        }
    }

    /// Attach queue: returns once the tile queued the replay for its parser, so the queue bounds the
    /// replays in memory.
    func run() {
        guard begin() else { return }
        let started = ContinuousClock.now
        do {
            let result = try launch.open()
            let control = ContinuousClock.now - started
            guard enter(.opened(result)) else { return }
            let replay = try result.pendingReplay?.read() ?? result.replay
            deliver(.opened(Opened(
                result: result, replay: replay, control: control, total: ContinuousClock.now - started,
            )))
            _ = settled.wait(timeout: .now() + HostStream.replaySettleTimeout)
        } catch {
            // A stop interrupts the transfer; its own request then ends the attach.
            guard enter(.failed(error)) else { return }
            deliver(.failed(error))
        }
    }

    /// Main actor: the tile queued the replay for its parser or does not need it any more.
    func settle() {
        settled.signal()
    }

    /// Ends the attach and the process it names. While the request is under way its answer decides
    /// which process that is; a lost answer leaves the key. A failed attach ends its tile by itself.
    func stop(_ signal: Int32) {
        let proceeds = lock.withLock {
            stopSignal = signal
            switch phase {
            case .waiting: return true
            case let .opened(result):
                result.pendingReplay?.cancel()
                return true
            case .opening, .failed: return false
            }
        }
        settle()
        if proceeds {
            endProcess()
        }
    }

    @MainActor
    func resumeWaiters(_ result: Result<Void, any Error>) {
        let resumed = waiters
        waiters = []
        resumed.forEach { $0.resume(with: result) }
    }

    private func begin() -> Bool {
        lock.withLock {
            guard stopSignal == nil else { return false }
            phase = .opening
            return true
        }
    }

    /// False when a stop came first; a stop that waited for this answer runs now.
    private func enter(_ next: Phase) -> Bool {
        let (stopped, wasOpening) = lock.withLock {
            let wasOpening = if case .opening = phase {
                true
            } else {
                false
            }
            if wasOpening || stopSignal == nil {
                phase = next
            }
            return (stopSignal != nil, wasOpening)
        }
        if stopped, wasOpening {
            endProcess()
        }
        return !stopped
    }

    private func endProcess() {
        let begins = lock.withLock {
            defer { isEnding = true }
            return !isEnding
        }
        guard begins else { return }
        let (process, failure): (Int32?, any Error) = lock.withLock {
            switch phase {
            case let .opened(result): (result.processIdentifier, HostClientError.unavailable)
            case let .failed(error): (nil, error)
            case .waiting, .opening: (nil, HostClientError.unavailable)
            }
        }
        let ending = Ending(process: process, failure: failure, deadline: Date().addingTimeInterval(Self.stopTimeout))
        DispatchQueue.global(qos: .userInitiated).async { [self] in end(ending) }
    }

    private struct Ending: Sendable {
        var process: Int32?
        var sent: Int32?
        var failure: any Error
        let deadline: Date
    }

    /// One look at the host, repeated until the process is gone or the deadline passed. A process once
    /// named ends even when its tile goes away; the key alone is asked again only for a tile that still
    /// holds this attach, since a later tile may have started its own process under it.
    private func end(_ current: Ending) {
        var ending = current
        do {
            if let signal = try endedSignal(&ending) {
                return deliver(.stopped(signal: signal))
            }
        } catch {
            TerminalHostClient.logger.error("remote stop: \(String(describing: error), privacy: .public)")
            if ending.process != nil {
                ending.failure = error
            }
        }
        guard Date() < ending.deadline else {
            let key = launch.key
            TerminalHostClient.logger.error("remote stop of \(key, privacy: .public) unconfirmed")
            return deliver(.failed(ending.failure))
        }
        let next = ending
        let queue = DispatchQueue.global(qos: .userInitiated)
        if next.process != nil {
            queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [self] in end(next) }
        } else {
            queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in self?.end(next) }
        }
    }

    /// An unconfirmed signal proves nothing: only the inventory without the process ends the stop.
    private func endedSignal(_ ending: inout Ending) throws -> Int32? {
        let signal = lock.withLock { stopSignal } ?? SIGTERM
        if ending.process == nil {
            ending.process = try launch.host.sessions().first { $0.key == launch.key }?.processIdentifier
        }
        guard let process = ending.process else { return signal }
        if ending.sent != signal {
            try send(signal, to: process)
            ending.sent = signal
        }
        return try launch.host.sessions().contains { $0.processIdentifier == process } ? nil : signal
    }

    private func send(_ signal: Int32, to process: Int32) throws {
        do {
            try launch.host.signal(key: launch.key, signal, process: process)
        } catch HostClientError.rejected {
            // Gone or parked under another key meanwhile: the inventory decides.
        }
    }

    private func deliver(_ outcome: Outcome) {
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated { report(self, outcome) }
        }
    }
}
