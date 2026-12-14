import Darwin
import Foundation
import TerminalHostProtocol

/// Protocol-v2 attachment (ADR 0038, Stufe 5): the app subscribes to a host session over the
/// socket itself instead of running the attach client in a second PTY. Frames are the same the
/// attach client exchanges; output and exit reach the main thread through the shared
/// `TerminalOutputScheduler`, in order, like `LocalProcess` output.
final class HostStream: TerminalOutputSource, @unchecked Sendable {
    /// Set once by `connect` before the write queue runs; -1 while attaching.
    private var descriptor: Int32 = -1
    private let readQueue = DispatchQueue(label: "de.exampleorg.TerminalCockpit.host-stream.read")
    /// Inactive until `connect` attached: input typed meanwhile waits here, in order, and reaches
    /// only the process the attach reply confirmed (TC#84).
    private let writeQueue = DispatchQueue(
        label: "de.exampleorg.TerminalCockpit.host-stream.write", attributes: .initiallyInactive,
    )
    // Lock-protected state below is internal for `HostStream+Scheduler.swift` only.
    /// Lock-protected; nil until attached.
    var source: DispatchSourceRead?
    let lock = NSLock()
    /// The connection ended (read side) or never came up; input is no longer written.
    var ended = false
    private var writesActivated = false
    /// The exit reached the main queue; like `LocalProcess.running`, only then is it not running.
    var exitDelivered = false
    /// The tile let go of this stream; queued events are dropped instead of reaching a new start.
    var detached = false
    let onOutput: @MainActor ([UInt8]) -> Void
    let onReplay: @MainActor ([UInt8]) -> Void
    let onExit: @MainActor (Int32) -> Void
    let scheduler: TerminalOutputScheduler
    /// Lock-protected: events waiting for the main thread and the bytes among them. Above the
    /// scheduler's limits the socket is not read, so a busy main thread back-pressures the host
    /// like the attach client's PTY did.
    var outbox: [Reader.Event] = []
    var outboxHead = 0
    var pendingOutput = 0
    var isReadingSuspended = false
    /// Lock-protected: output after a replay waits until the tile queued the whole replay for
    /// its parser (`releaseReplay`), so no live byte overtakes a replayed one (TC#84).
    var replayHeld = false
    /// Lock-protected: the attach request went out; a stream let go before never sends one.
    var attachRequested = false
    /// Signalled once the tile queued the delivered replay, or the stream ended or was let go:
    /// the attach queue's slot lasts until then (see `connect`).
    let replaySettled = DispatchSemaphore(value: 0)
    /// Lock-protected: `replaySettled` was signalled.
    var isReplaySettled = false
    /// Lock-protected copy of the tile's focus, refreshed on the main thread for the read queue.
    var isFocused = false
    /// Guarded local-only reconnect metadata for PTYHost `reopen` fallback after parking.
    var reconnectMetadata: ReconnectMetadata?
    let offsetTracker = OffsetTracker()
    /// Uptime (ns) until which small output counts as the answer to the user's input.
    private var keystrokeDeadline: UInt64 = 0
    /// Main thread: the owning tile's focus and parser state; nil reports an unfocused tile.
    @MainActor var priorityProvider: (@MainActor () -> TerminalOutputPriority)?

    var isRunning: Bool {
        lock.withLock { !exitDelivered }
    }

    private var isConnected: Bool {
        lock.withLock { !ended }
    }

    var deliveredOffset: UInt64 {
        offsetTracker.current
    }

    var canReconnectLocally: Bool {
        lock.withLock { reconnectMetadata?.isLocal == true }
    }

    /// Attaches synchronously (bounded by `timeout`) and then streams on a background queue.
    convenience init(
        paths: HostPaths, key: String, offset: UInt64, size: (columns: Int, rows: Int), timeout: TimeInterval,
        scheduler: TerminalOutputScheduler = .shared, isLocal: Bool = true,
        output: @escaping @MainActor ([UInt8]) -> Void, exit: @escaping @MainActor (Int32) -> Void,
    ) throws {
        self.init(scheduler: scheduler, output: output, replay: output, exit: exit)
        configureReconnect(.init(
            paths: paths, key: key, expectedProcess: nil, timeout: timeout, isLocal: isLocal,
        ))
        try connect(Attachment(
            paths: paths, key: key, offset: offset, size: size, timeout: timeout, isLocal: isLocal,
        ))
    }

    /// A stream that runs (and buffers input) before it is attached; `connect` attaches it.
    init(
        scheduler: TerminalOutputScheduler = .shared, output: @escaping @MainActor ([UInt8]) -> Void,
        replay: @escaping @MainActor ([UInt8]) -> Void, exit: @escaping @MainActor (Int32) -> Void,
    ) {
        let tracker = offsetTracker
        onOutput = { bytes in
            tracker.advance(by: bytes.count)
            output(bytes)
        }
        onReplay = { bytes in
            tracker.resetToBase()
            replay(bytes)
        }
        onExit = exit
        self.scheduler = scheduler
        scheduler.register(self)
    }

    func configureReconnect(_ metadata: ReconnectMetadata) {
        lock.withLock { reconnectMetadata = metadata }
    }

    deinit {
        lock.withLock {
            if isReadingSuspended {
                source?.resume()
            }
            scheduler.adjustPending(by: -pendingOutput)
            // An inactive dispatch object must not be released.
            if !writesActivated {
                writeQueue.activate()
            }
        }
        source?.cancel()
    }

    /// Attach thread: takes over the attached socket. The replay goes ahead of the first read,
    /// then queued input is written; a tile that let go meanwhile only closes the socket.
    func activate(socket: Int32, decoder: HostFrameDecoder, replay: [UInt8]) {
        HostSocket.setTimeout(socket, 0)
        descriptor = socket
        guard lock.withLock({ !detached && !ended }) else {
            close(socket)
            failAttachment()
            return
        }
        if !replay.isEmpty {
            deliver(.replay(replay))
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: readQueue)
        let reader = Reader(decoder: decoder)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            reader.read(from: socket) { event in self.deliver(event) }
        }
        // Shutting down unblocks a write stuck on an ended connection; the descriptor is closed
        // behind every queued write, so none of them can reach a reused descriptor number.
        source.setCancelHandler { [writeQueue] in
            shutdown(socket, SHUT_RDWR)
            writeQueue.async { close(socket) }
        }
        lock.withLock {
            self.source = source
            writesActivated = true
        }
        source.activate()
        writeQueue.activate()
        // Frames already decoded behind the reply (output from `offset`) must not wait for I/O.
        readQueue.async { [weak self] in
            guard let self else { return }
            reader.drain { event in self.deliver(event) }
        }
    }

    /// The attachment did not come up: the tile ends like a lost connection, and input typed
    /// meanwhile is dropped instead of written anywhere.
    func failAttachment() {
        deliver(.ended(Self.lostConnectionStatus))
        lock.withLock {
            guard !writesActivated else { return }
            writesActivated = true
            writeQueue.activate()
        }
    }

    /// Stops delivering; the socket closes once queued input is written.
    func detach() {
        lock.withLock {
            detached = true
            dropOutbox()
            settleReplay()
        }
    }

    /// Main thread: input reached this tile. In the focused tile its small output answers the
    /// key and takes the keystroke path for the scheduler's keystroke window.
    func noteUserInput(focused: Bool) {
        let deadline = scheduler.keystrokeDeadline
        lock.withLock {
            isFocused = focused
            keystrokeDeadline = focused ? deadline : 0
        }
    }

    /// Each queued write keeps the stream alive, so input sent just before a tile lets go of it
    /// still reaches the host before the socket closes.
    func enqueue(_ frame: HostFrame) {
        guard isConnected else { return }
        writeQueue.async {
            guard self.isConnected else { return }
            // A failed write ends the stream through the reader's EOF, like the attach client.
            try? HostSocket.writeAll(self.descriptor, frame.encoded)
        }
    }

    /// Read queue: queues events for the scheduler.
    func deliver(_ event: Reader.Event) {
        let route: Route = lock.withLock {
            switch event {
            case let .output(bytes):
                return queueOutput(bytes)
            case .replay:
                guard !detached else { return .none }
                outbox.append(event)
                return .pass(urgent: isFocused)
            case .ended:
                guard !ended else { return .none }
                ended = true
                settleReplay()
                outbox.append(event)
                source?.cancel()
                guard !detached else {
                    dropOutbox()
                    return .none
                }
                return .pass(urgent: isFocused)
            }
        }
        switch route {
        case .none: return
        case let .pass(urgent): scheduler.requestPass(urgent: urgent)
        case .immediate: scheduler.deliverImmediately(self)
        }
    }

    /// Lock held. A stream stops reading above its own limit, or above the total while it is not
    /// the focused tile, which keeps its own reserve.
    private func queueOutput(_ bytes: [UInt8]) -> Route {
        guard !detached else { return .none }
        for start in stride(from: 0, to: bytes.count, by: Self.deliveryChunk) {
            outbox.append(.output(Array(bytes[start ..< min(start + Self.deliveryChunk, bytes.count)])))
        }
        pendingOutput += bytes.count
        scheduler.adjustPending(by: bytes.count)
        if !isReadingSuspended, scheduler.stopsReading(streamPending: pendingOutput, isFocused: isFocused) {
            isReadingSuspended = true
            source?.suspend()
        }
        let keystroke = scheduler.takesKeystrokePath(
            isFocused: isFocused, streamPending: pendingOutput, keystrokeDeadline: keystrokeDeadline,
        )
        return keystroke ? .immediate : .pass(urgent: isFocused)
    }

    /// Lock held: forgets queued events and their share of the total.
    private func dropOutbox() {
        outbox.removeAll()
        outboxHead = 0
        scheduler.adjustPending(by: -pendingOutput)
        pendingOutput = 0
    }
}
