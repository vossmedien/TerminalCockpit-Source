import Darwin
import Dispatch
import Foundation

/// Owns a nonblocking pipe descriptor. Only this queue writes frames or retires its descriptor.
final class AppServerInputWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "de.exampleorg.TerminalCockpit.app-server-input", qos: .userInitiated)
    private let descriptor: Int32
    private let source: any DispatchSourceWrite
    private var waiting = false
    private var closed = false
    private var entries: [AppServerInputEntry] = []

    init(handle: FileHandle) throws {
        let descriptor = fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard descriptor >= 0 else { throw Self.posixError() }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0 else {
            let error = Self.posixError()
            Darwin.close(descriptor)
            throw error
        }
        self.descriptor = descriptor
        source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.resumeAfterReadiness() }
        // No FileHandle close races an in-flight write, and no callback can use a recycled FD.
        source.setCancelHandler { Darwin.close(descriptor) }
    }

    deinit {
        source.cancel()
        if !waiting {
            source.resume()
        }
    }

    func send(
        _ data: Data, requestID: Int? = nil, method: String = "stdio/write", timeout: Duration,
        deadline: ContinuousClock.Instant? = nil,
        authorize: @escaping @Sendable () async throws -> Void = {},
    ) async throws {
        guard !data.isEmpty else { return }
        let entry = AppServerInputEntry(
            data: data, requestID: requestID, method: method,
            deadline: deadline ?? ContinuousClock.now.advanced(by: timeout), authorize: authorize,
        )
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                queue.async { self.enqueue(entry, continuation: continuation) }
            }
        } onCancel: {
            self.queue.async { self.abort(entry, error: CancellationError()) }
        }
    }

    func cancel(requestID: Int, error: any Error) {
        queue.async {
            guard let entry = self.entries.first(where: { $0.requestID == requestID }) else { return }
            self.abort(entry, error: error)
        }
    }

    func close() {
        queue.async { self.terminate() }
    }

    /// A queue-consistent observation of an unbegun frame waiting on pipe backpressure.
    func waitingForFirstByte() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.waiting && self.entries.first?.offset == 0)
            }
        }
    }

    private func enqueue(_ entry: AppServerInputEntry, continuation: CheckedContinuation<Void, any Error>) {
        entry.continuation = continuation
        if let result = entry.result {
            entry.continuation = nil
            continuation.resume(with: result)
            return
        }
        guard !closed else { finish(entry, with: .failure(CodexAppServerError.transportClosed(nil))); return }
        entries.append(entry)
        entry.timer = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: entry.deadline) }
            catch { return }
            self?.queue.async { [weak self] in self?.expire(entry) }
        }
        if entries.count == 1 {
            startNext()
        }
    }

    private func startNext() {
        guard !closed, let entry = entries.first, entry.authorization == nil else { return }
        guard ContinuousClock.now < entry.deadline else { expire(entry); return }
        entry.authorization = Task { [weak self] in
            do {
                try await AppServerAuthorizationFailure.check(entry.authorize)
                try Task.checkCancellation()
                self?.queue.async { [weak self] in self?.authorized(entry) }
            } catch {
                self?.queue.async { [weak self] in self?.abort(entry, error: error) }
            }
        }
    }

    private func authorized(_ entry: AppServerInputEntry) {
        guard !closed, entries.first === entry, entry.result == nil else { return }
        entry.authorized = true
        drain()
    }

    private func resumeAfterReadiness() {
        setWaiting(false)
        guard !closed else { return }
        if let entry = entries.first, entry.offset == 0 {
            // EAGAIN wrote no bytes. A permit from before backpressure cannot start this frame.
            entry.authorized = false
            entry.authorization = nil
            startNext()
        } else {
            drain()
        }
    }

    private func drain() {
        setWaiting(false)
        guard !closed, let entry = entries.first, entry.authorized else { return }
        guard ContinuousClock.now < entry.deadline else { expire(entry); return }
        let written = entry.data.withUnsafeBytes { buffer in
            guard let address = buffer.baseAddress else { errno = EINVAL; return -1 }
            return Darwin.write(
                descriptor,
                address.advanced(by: entry.offset),
                min(64 * 1024, buffer.count - entry.offset),
            )
        }
        if written > 0 {
            entry.offset += written
            if entry.offset == entry.data.count {
                entries.removeFirst()
                finish(entry, with: .success(()))
                startNext()
            } else {
                // Yield this queue between chunks so stop/cancel can retire a partial frame promptly.
                queue.async { self.drain() }
            }
        } else if written < 0, errno == EINTR {
            queue.async { self.drain() }
        } else if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
            setWaiting(true)
        } else {
            terminate()
        }
    }

    private func expire(_ entry: AppServerInputEntry) {
        abort(entry, error: CodexAppServerError.requestTimedOut(method: entry.method))
    }

    private func abort(_ entry: AppServerInputEntry, error: any Error) {
        guard entry.result == nil else { return }
        if entry.offset > 0 {
            // The next frame must never follow an incomplete JSON line, including on cancellation.
            terminate()
            return
        }
        let index = entries.firstIndex { $0 === entry }
        if let index {
            entries.remove(at: index)
        }
        let failure = (error as? AppServerAuthorizationFailure) ?? AppServerAuthorizationFailure(underlying: error)
        finish(entry, with: .failure(failure))
        if index == 0 {
            setWaiting(false)
            startNext()
        }
    }

    private func finish(_ entry: AppServerInputEntry, with result: Result<Void, any Error>) {
        guard entry.result == nil else { return }
        entry.result = result
        entry.timer?.cancel()
        entry.authorization?.cancel()
        let continuation = entry.continuation
        entry.continuation = nil
        continuation?.resume(with: result)
    }

    private func setWaiting(_ value: Bool) {
        guard waiting != value, !closed else { return }
        waiting = value
        if value {
            source.resume()
        } else {
            source.suspend()
        }
    }

    private func terminate() {
        guard !closed else { return }
        closed = true
        source.cancel()
        if !waiting {
            source.resume(); waiting = true
        }
        let pending = entries
        entries.removeAll()
        for entry in pending {
            finish(entry, with: .failure(CodexAppServerError.transportClosed(nil)))
        }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

private final class AppServerInputEntry: @unchecked Sendable {
    let data: Data
    let requestID: Int?
    let method: String
    let deadline: ContinuousClock.Instant
    let authorize: @Sendable () async throws -> Void
    var continuation: CheckedContinuation<Void, any Error>?
    var result: Result<Void, any Error>?
    var authorization: Task<Void, Never>?
    var timer: Task<Void, Never>?
    var authorized = false
    var offset = 0

    init(
        data: Data, requestID: Int?, method: String, deadline: ContinuousClock.Instant,
        authorize: @escaping @Sendable () async throws -> Void,
    ) {
        self.data = data
        self.requestID = requestID
        self.method = method
        self.deadline = deadline
        self.authorize = authorize
    }
}
