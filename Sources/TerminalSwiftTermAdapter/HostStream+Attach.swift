import Darwin
import Foundation
import TerminalHostProtocol

/// Attaching a stream: synchronously for the attach-client era's callers and tests, or on the
/// attach queue off the main actor (TC#84). Either way the reply must name the process the
/// tile verified, before any input is written to it.
extension HostStream {
    struct ReconnectMetadata: Sendable {
        let paths: HostPaths
        let key: String
        let expectedProcess: Int32?
        let timeout: TimeInterval
        let isLocal: Bool
    }

    final class OffsetTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var baseOffset: UInt64 = 0
        private var hasInitialized = false
        private var delivered: UInt64 = 0

        func setBaseOffset(_ offset: UInt64) {
            lock.withLock {
                baseOffset = offset
                delivered = offset
                hasInitialized = true
            }
        }

        func resetToBase() {
            lock.withLock {
                delivered = baseOffset
                hasInitialized = true
            }
        }

        func advance(by count: Int) {
            lock.withLock {
                if !hasInitialized {
                    delivered = baseOffset
                    hasInitialized = true
                }
                delivered &+= UInt64(count)
            }
        }

        var current: UInt64 {
            lock.withLock { delivered }
        }
    }

    /// Wait status the attach client reported when its socket closed without an exit frame.
    static let lostConnectionStatus: Int32 = 1 << 8

    /// Output reaches the main thread in slices of this size, one at a time: a PTY handed the
    /// attach client's output in small reads, so a large frame must not become one long parse.
    static let deliveryChunk = 8 * 1024
    static let inputFrameLimit = 64 * 1024
    /// Longest wait for a tile to queue its replay; a tile that went away never does.
    static let replaySettleTimeout: TimeInterval = 10

    struct Attachment: @unchecked Sendable {
        let paths: HostPaths
        let key: String
        var offset: UInt64
        var size: (columns: Int, rows: Int)
        let timeout: TimeInterval
        /// The process `open`/`reopen` returned and the tile verified; nil accepts the reply's.
        var expectedProcess: Int32?
        /// Read before the attach request, so the replay ends exactly where `offset` starts.
        var pendingReplay: HostPendingReplay?
        /// Nothing reached the tile yet, so output the ring dropped since `offset` is replaced by
        /// a fresh replay instead of skipped (background attach only).
        var replaysOnGap = false
        /// Local PTYHost socket only; remote stand-ins never use `HostStream`.
        var isLocal = true
    }

    private struct Attached {
        let socket: Int32
        let decoder: HostFrameDecoder
        /// Where the host's output starts; nil from hosts that do not report it.
        let start: UInt64?
    }

    var isDetached: Bool {
        lock.withLock { detached }
    }

    /// Off the main actor when called from the attach queue: reads the deferred replay, connects
    /// and attaches. Throws without touching the stream; the caller then ends it. A stream its
    /// tile let go (a restart or reopen while the job waited) ends without an attach request:
    /// the host would hand the session over and close the tile's newer stream. With a replay,
    /// returns once the tile queued it, so the attach queue bounds the replays in memory (TC#84).
    func connect(_ attachment: Attachment) throws {
        configureReconnect(.init(
            paths: attachment.paths, key: attachment.key, expectedProcess: attachment.expectedProcess,
            timeout: attachment.timeout, isLocal: attachment.isLocal,
        ))
        guard !isDetached else {
            failAttachment()
            return
        }
        var attachment = attachment
        var replay = try attachment.pendingReplay?.read() ?? []
        var attached = try attach(attachment)
        if let current = attached, let start = current.start, start != attachment.offset {
            if attachment.replaysOnGap {
                // The ring dropped output since the replay ended; neither reached the tile yet.
                close(current.socket)
                (attachment.offset, replay) = try Self.freshReplay(attachment)
                attached = try attachContinuing(attachment)
            } else {
                TerminalHostClient.logger.notice("attach skipped output up to \(start, privacy: .public)")
            }
        }
        guard let attached else {
            failAttachment()
            return
        }
        offsetTracker.setBaseOffset(attached.start ?? attachment.offset)
        activate(socket: attached.socket, decoder: attached.decoder, replay: replay)
        if !replay.isEmpty {
            _ = replaySettled.wait(timeout: .now() + Self.replaySettleTimeout)
        }
    }

    func fetchReplayOffMainActor() async throws -> (offset: UInt64, replay: [UInt8]) {
        let metadata: ReconnectMetadata? = lock.withLock {
            guard !detached, !ended else { return nil }
            return reconnectMetadata
        }
        guard let metadata, metadata.isLocal else {
            throw HostClientError.rejected("local reconnect unavailable")
        }
        return try await Task.detached(priority: .userInitiated) {
            try HostStream.fetchReplay(metadata)
        }.value
    }

    /// Frames of at most 64 KiB, like the attach client's reads; one frame may not exceed the
    /// protocol's payload limit, which a large paste would.
    func send(_ bytes: ArraySlice<UInt8>) {
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let end = bytes.index(start, offsetBy: Self.inputFrameLimit, limitedBy: bytes.endIndex) ?? bytes.endIndex
            enqueue(HostFrame(kind: .input, payload: Array(bytes[start ..< end])))
            start = end
        }
    }

    func resize(columns: Int, rows: Int) {
        enqueue(.resize(columns: columns, rows: rows))
    }

    /// Lock held: frees the attach queue's slot once.
    func settleReplay() {
        guard !isReplaySettled else { return }
        isReplaySettled = true
        replaySettled.signal()
    }

    /// An attachment right behind a fresh replay; a second gap ends the tile instead of looping.
    private func attachContinuing(_ attachment: Attachment) throws -> Attached? {
        guard let attached = try attach(attachment) else { return nil }
        guard attached.start.map({ $0 == attachment.offset }) ?? true else {
            close(attached.socket)
            throw HostClientError.rejected("replay gap")
        }
        return attached
    }

    /// Nil when the tile let go before the request went out.
    private func attach(_ attachment: Attachment) throws -> Attached? {
        let socket = try HostSocket.connect(path: attachment.paths.socket, timeout: attachment.timeout)
        var decoder = HostFrameDecoder()
        do {
            guard let response = try requestAttachment(socket, attachment, decoder: &decoder) else {
                close(socket)
                return nil
            }
            return Attached(socket: socket, decoder: decoder, start: response.offset)
        } catch {
            close(socket)
            throw error
        }
    }

    private func requestAttachment(
        _ socket: Int32, _ attachment: Attachment, decoder: inout HostFrameDecoder,
    ) throws -> HostResponse? {
        guard HostSocket.peerIsCurrentUser(socket) else { throw HostSocketError.system("peer", EACCES) }
        var request = HostRequest(operation: .attach, key: attachment.key)
        request.offset = attachment.offset
        request.columns = attachment.size.columns
        request.rows = attachment.size.rows
        // Current hosts refuse another process before they touch the session's client or size.
        request.expectedProcessIdentifier = attachment.expectedProcess
        let frame = try HostFrame.control(request).encoded
        let proceeds = lock.withLock {
            guard !detached else { return false }
            attachRequested = true
            return true
        }
        guard proceeds else { return nil }
        try HostSocket.writeAll(socket, frame)
        let reply = try HostSocket.readFrame(socket, decoder: &decoder)
        guard reply.kind == .control else { throw HostClientError.rejected("invalid attach frame") }
        let response = try reply.decode(HostResponse.self)
        if let error = response.error {
            throw HostClientError.rejected(error)
        }
        // Second stage for hosts that ignore the expected process: the key may name another
        // process by now (stopped and started again between the verification and this request);
        // keys typed into this tile must not reach it.
        if let expected = attachment.expectedProcess, response.processIdentifier != expected {
            throw HostClientError.rejected("attached process changed")
        }
        return response
    }

    /// The session's current replay and its end, from a `reopen` that never starts a process.
    private static func freshReplay(_ attachment: Attachment) throws -> (offset: UInt64, replay: [UInt8]) {
        try fetchReplay(.init(
            paths: attachment.paths, key: attachment.key, expectedProcess: attachment.expectedProcess,
            timeout: attachment.timeout, isLocal: attachment.isLocal,
        ))
    }

    static func fetchReplay(_ metadata: ReconnectMetadata) throws -> (offset: UInt64, replay: [UInt8]) {
        guard metadata.isLocal else { throw HostClientError.rejected("remote reconnect unsupported") }
        let socket = try HostSocket.connect(path: metadata.paths.socket, timeout: metadata.timeout)
        defer { close(socket) }
        guard HostSocket.peerIsCurrentUser(socket) else { throw HostSocketError.system("peer", EACCES) }
        try HostSocket.writeAll(socket, HostFrame.control(HostRequest(operation: .reopen, key: metadata.key)).encoded)
        var decoder = HostFrameDecoder()
        let reply = try HostSocket.readFrame(socket, decoder: &decoder)
        guard reply.kind == .control else { throw HostClientError.rejected("invalid reopen frame") }
        let response = try reply.decode(HostResponse.self)
        if let error = response.error {
            throw HostClientError.rejected(error)
        }
        guard response.sessionExists == true, let offset = response.offset, let length = response.replayLength else {
            throw HostClientError.rejected("retained process disappeared")
        }
        if let expected = metadata.expectedProcess, response.processIdentifier != expected {
            throw HostClientError.rejected("attached process changed")
        }
        return try (offset, HostPendingReplay.read(socket, decoder: &decoder, length: length))
    }
}
