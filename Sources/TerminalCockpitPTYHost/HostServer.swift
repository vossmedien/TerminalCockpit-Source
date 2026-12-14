import Darwin
import Dispatch
import Foundation
import OSLog
import PerformanceSupport
import TerminalHostProtocol

/// The host's single-threaded event loop over the listening socket, the client connections and
/// the terminals of all sessions.
final class HostServer {
    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "PTYHost")
    static let idleExitDelay: TimeInterval = 60
    static let exitedRetention: TimeInterval = 30
    static let maintenanceIntervalNanoseconds: UInt64 = 250_000_000
    static let bufferedWorkPollTimeoutMilliseconds: Int32 = 10
    static let maxPendingExitRetries = 20

    let hostExecutable: String
    let listener: Int32
    let eventLoop: HostEventLoop
    var connections: [HostConnection] = []
    var sessions: [String: HostSession] = [:]
    var exitedAt: [String: Date] = [:]
    var pendingExitChecks: [String: Int] = [:]
    let memorySignals = HostMemorySignals()
    let admission: HostStartLedger
    let resourceReading: (() -> HostResourceSnapshot)?
    var startWatchers: [Int32: HostStartTicket] = [:]
    var hostedStarts: [String: (ticket: HostStartTicket, readyAt: Date)] = [:]
    var hostedRequests: [String: HostStartRequest] = [:]
    var needsAdmissionMaintenance = false
    var isIdle = true
    var idleSince = Date()
    var nextMaintenanceAt: UInt64 = 0

    init(
        paths: HostPaths, hostExecutable: String, startLimits: HostStartLimits = HostStartLimits(),
        resourceReading: (() -> HostResourceSnapshot)? = nil,
        memoryChecksEnabled: @escaping () -> Bool = { HostMemoryAdmissionPolicy.isEnabled },
    ) throws {
        self.hostExecutable = hostExecutable
        admission = HostStartLedger(limits: startLimits, memoryChecksEnabled: memoryChecksEnabled)
        self.resourceReading = resourceReading
        try paths.prepare()
        let listener: Int32
        listener = try HostSocket.listen(path: paths.socket)
        HostSocket.setNonBlocking(listener)
        do {
            eventLoop = try HostEventLoop(listener: listener)
        } catch {
            close(listener)
            throw error
        }
        self.listener = listener
    }

    deinit { close(listener) }

    func run() {
        signal(SIGPIPE, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        Self.logger.notice("host started pid \(getpid(), privacy: .public)")
        while true {
            step()
            if shouldExitWhenIdle() {
                Self.logger.notice("host idle, exiting")
                return
            }
        }
    }

    func step() {
        stepOnce(timeout: nextTimeout(now: Date()))
    }

    func stepOnce(timeout: timespec?) {
        syncEventLoop()
        let batch = eventLoop.wait(timeout: timeout)
        dispatch(batch)
        maintainIfDue(now: Date())
    }

    func nextTimeout(now: Date = Date()) -> timespec? {
        if !pendingExitChecks.isEmpty || connections.contains(where: { $0.needsService && canService($0) }) {
            return Self.timespec(milliseconds: Self.bufferedWorkPollTimeoutMilliseconds)
        }
        var earliestSeconds: TimeInterval?
        if !startWatchers.isEmpty || !hostedStarts.isEmpty || admission.hasOutstandingStarts {
            earliestSeconds = Double(Self.maintenanceIntervalNanoseconds) / 1_000_000_000
        }
        if let earliestExit = exitedAt.values.min() {
            let remaining = max(0.001, earliestExit.addingTimeInterval(Self.exitedRetention).timeIntervalSince(now))
            earliestSeconds = earliestSeconds.map { min($0, remaining) } ?? remaining
        }
        if sessions.isEmpty, connections.isEmpty, !admission.hasOutstandingStarts {
            let remaining = max(0.001, idleSince.addingTimeInterval(Self.idleExitDelay).timeIntervalSince(now))
            earliestSeconds = earliestSeconds.map { min($0, remaining) } ?? remaining
        }
        return earliestSeconds.map(Self.timespec(seconds:))
    }

    func watchExit(of session: HostSession) {
        if !eventLoop.watchProcessExit(pid: session.processIdentifier), !collectExit(of: session) {
            pendingExitChecks[session.key] = 0
        }
    }

    @discardableResult
    func collectExit(of session: HostSession, now: Date = Date()) -> Bool {
        guard session.pollExit() else { return false }
        pendingExitChecks[session.key] = nil
        forwardOutput(of: session)
        exitedAt[session.key] = now
        let status = session.exitStatus ?? 0
        if session.pendingInputCount > 0 {
            Self.logger
                .error(
                    "native process exited with pending input bytes \(session.pendingInputCount, privacy: .public)",
                )
        }
        Self.logger.notice("\(session.key, privacy: .public) exited status \(status, privacy: .public)")
        if let client = session.client {
            client.send(.exit(status: status))
            client.closeWhenFlushed = true
        }
        needsAdmissionMaintenance = true
        return true
    }

    func forwardOutput(of session: HostSession) {
        let bytes = session.readOutput()
        if session.primaryClosed {
            eventLoop.forgetTerminal(session.primary)
        }
        guard !bytes.isEmpty, let client = session.client, !client.isClosed else { return }
        client.send(HostFrame(kind: .output, payload: bytes))
    }

    func remove(_ key: String) {
        if let session = sessions[key] {
            session.closePrimary()
            eventLoop.forgetTerminal(session.primary)
            eventLoop.forgetProcess(session.processIdentifier)
        }
        pendingExitChecks[key] = nil
        sessions[key] = nil
        exitedAt[key] = nil
    }

    func shouldExitWhenIdle(now: Date = Date()) -> Bool {
        isIdle && now.timeIntervalSince(idleSince) >= Self.idleExitDelay
    }

    func acceptClients() {
        for _ in 0 ..< 16 {
            let descriptor = accept(listener, nil, nil)
            guard descriptor >= 0 else { return }
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            var on: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            guard HostSocket.peerIsCurrentUser(descriptor) else {
                Self.logger.error("rejected client of another user")
                close(descriptor)
                continue
            }
            connections.append(HostConnection(descriptor: descriptor))
        }
    }
}
