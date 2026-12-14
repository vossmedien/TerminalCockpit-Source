import CodexAppServerProtocol
import Darwin
import Dispatch
import Foundation

enum AppServerOutputRead: Sendable {
    case data(Data)
    case failure(Int32)
}

/// Owns a nonblocking read descriptor; one awaited chunk preserves FIFO and backpressure.
final class AppServerOutputReader: @unchecked Sendable {
    private let descriptor: Int32
    private let source: (any DispatchSourceRead)?
    private let progress: TerminationDrainReadProgress
    private let queue = DispatchQueue(label: "de.exampleorg.TerminalCockpit.app-server-output", qos: .userInitiated)
    private var waiting = false
    private var terminalRead: AppServerOutputRead?
    private var pending: CheckedContinuation<AppServerOutputRead, Never>?

    init(handle: FileHandle, progress: TerminationDrainReadProgress) {
        self.progress = progress
        let descriptor = fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        let flags = descriptor >= 0 ? fcntl(descriptor, F_GETFL) : -1
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            terminalRead = .failure(errno)
            if descriptor >= 0 {
                Darwin.close(descriptor)
            }
            self.descriptor = -1
            source = nil
            return
        }
        self.descriptor = descriptor
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        self.source = source
        source.setEventHandler { [weak self] in self?.readAvailable() }
        // This queue retires the owned FD only after its final callback, never during a read.
        source.setCancelHandler { Darwin.close(descriptor) }
    }

    deinit {
        source?.cancel()
        if !waiting {
            source?.resume()
        }
    }

    func read() async -> AppServerOutputRead {
        await withCheckedContinuation { continuation in
            queue.async {
                if let terminalRead = self.terminalRead {
                    continuation.resume(returning: terminalRead)
                    return
                }
                precondition(self.pending == nil, "Only one output read may be pending")
                self.pending = continuation
                self.readAvailable()
            }
        }
    }

    func close() {
        queue.async { self.finish(.failure(ECANCELED)) }
    }

    private func readAvailable() {
        guard pending != nil, terminalRead == nil else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var count: Int
        repeat {
            count = Darwin.read(descriptor, &buffer, buffer.count)
        } while count < 0 && errno == EINTR
        if count < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK {
                setWaiting(true)
            } else {
                finish(.failure(errno))
            }
            return
        }
        guard count > 0 else { finish(.data(Data())); return }
        setWaiting(false)
        // Record before the actor hop so the drain watchdog sees unconsumed bytes.
        progress.record()
        let continuation = pending
        pending = nil
        continuation?.resume(returning: .data(Data(bytes: buffer, count: count)))
    }

    private func setWaiting(_ value: Bool) {
        guard waiting != value else { return }
        waiting = value
        if value {
            source?.resume()
        } else {
            source?.suspend()
        }
    }

    private func finish(_ read: AppServerOutputRead) {
        guard terminalRead == nil else { return }
        terminalRead = read
        source?.cancel()
        if !waiting {
            source?.resume(); waiting = true
        }
        let continuation = pending
        pending = nil
        continuation?.resume(returning: read)
    }
}

extension CodexAppServerClient {
    func installReaders() {
        guard outputReadTask == nil, !stopping, terminalFailure == nil else { return }
        let reader = outputReader
        outputReadTask = Task { [weak self, reader] in
            // Abfrageschleife: blockierendes Lesen der App-Server-Zeilen, kein Polling; Grenze ist das Verbindungsende.
            while !Task.isCancelled {
                let read = await reader.read()
                guard await self?.consumeOutputRead(read) == true else { return }
            }
        }
    }

    func consumeOutputRead(_ read: AppServerOutputRead) async -> Bool {
        switch read {
        case let .data(data):
            let hasRecordedProgress = !data.isEmpty
            defer {
                if hasRecordedProgress {
                    terminationDrainReadProgress.consumed()
                }
            }
            guard !stopping, terminalFailure == nil else { return false }
            await consumeRead(data)
            return !data.isEmpty && !stopping && terminalFailure == nil
        case .failure:
            guard !stopping, terminalFailure == nil else { return false }
            await invalidateTransport(with: .transportClosed(knownTerminationStatus))
            return false
        }
    }

    func consumeRead(_ data: Data) async {
        guard !data.isEmpty else {
            await outputReachedEOF()
            return
        }
        recordTerminationDrainProgress()
        await receive(data)
    }

    func receive(_ data: Data) async {
        let result = accumulator.append(data)
        for line in result.lines where terminalFailure == nil {
            guard await handle(line) else { return }
        }

        if let error = result.failure {
            let failure: CodexAppServerError = switch error {
            case let .frameTooLarge(maximumBytes, observedBytes):
                .frameTooLarge(maximumBytes: maximumBytes, observedBytes: observedBytes)
            case let .incompleteFrame(byteCount):
                .incompleteMessage(byteCount: byteCount)
            }
            await invalidateTransport(with: failure)
        }
    }

    func handle(_ line: Data) async -> Bool {
        let message: JSONRPCWireMessage
        do { message = try JSONDecoder().decode(JSONRPCWireMessage.self, from: line) }
        catch {
            await invalidateTransport(with: .invalidMessage(error.localizedDescription))
            return false
        }

        if let method = message.method {
            let notification = AppServerNotification(
                method: method,
                params: message.params,
                requestID: message.id,
            )
            await notificationInbox.append(notification, byteCount: line.count)
        } else if let id = message.id?.integerValue, let request = pending.removeValue(forKey: id) {
            request.timeout.cancel()
            if let error = message.error {
                request.response.resolve(.failure(CodexAppServerError.server(
                    code: error.code,
                    message: error.message,
                )))
            } else {
                request.response.resolve(.success(message.result ?? .object([:])))
            }
        } else if message.id == nil {
            await invalidateTransport(with: .invalidMessage("missing_json_rpc_id_or_method"))
            return false
        }
        return true
    }
}
