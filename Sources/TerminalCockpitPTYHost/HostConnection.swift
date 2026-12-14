import Darwin
import TerminalHostProtocol

/// One non-blocking client socket with its pending output.
final class HostConnection {
    /// Above this much unsent output the session stops reading its terminal until the client
    /// caught up, so a slow viewer slows the agent down like a real terminal instead of growing
    /// memory or blocking the other sessions.
    static let backpressureLimit = 1024 * 1024
    static let byteBudget = 64 * 1024
    /// Stop new reads once a maximum-sized frame fits; one final read may overshoot by byteBudget.
    static let bufferedLimit = HostFrame.maximumPayload + HostFrame.headerSize

    let descriptor: Int32
    var decoder = HostFrameDecoder()
    /// Session key once this connection became an attach stream.
    var attachedKey: String?
    /// The attached session avoids re-hashing its key on every host poll turn.
    /// The server owns sessions, so this must not retain a retired session by itself.
    weak var attachedSession: HostSession?
    var isClosed = false
    private(set) var readEnded = false
    var needsService = false
    private(set) var bufferedCount = 0
    /// Close after the pending output was sent.
    var closeWhenFlushed = false
    private var outbox: [UInt8] = []
    private var outboxStart = 0
    private var readBuffer = [UInt8](repeating: 0, count: HostConnection.byteBudget)

    init(descriptor: Int32) {
        self.descriptor = descriptor
        HostSocket.setNonBlocking(descriptor)
    }

    var pendingCount: Int {
        outbox.count - outboxStart
    }

    var isBackedUp: Bool {
        pendingCount > Self.backpressureLimit
    }

    func send(_ frame: HostFrame) {
        guard !isClosed else { return }
        let length = UInt32(frame.payload.count)
        outbox.reserveCapacity(outbox.count + HostFrame.headerSize + frame.payload.count)
        outbox.append(frame.kind.rawValue)
        outbox.append(UInt8(length >> 24 & 0xFF))
        outbox.append(UInt8(length >> 16 & 0xFF))
        outbox.append(UInt8(length >> 8 & 0xFF))
        outbox.append(UInt8(length & 0xFF))
        outbox.append(contentsOf: frame.payload)
    }

    /// One poll turn writes at most 64 KiB and makes at most four syscalls.
    func flush() {
        var remaining = Self.byteBudget
        for _ in 0 ..< 4 where pendingCount > 0 && remaining > 0 && !isClosed {
            let written = outbox.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                return write(descriptor, base + outboxStart, min(pendingCount, remaining))
            }
            if written > 0 {
                outboxStart += written
                remaining -= written
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN {
                break
            } else {
                close()
                return
            }
        }
        if pendingCount == 0 {
            outbox.removeAll(keepingCapacity: outbox.count < 256 * 1024)
            outboxStart = 0
            if closeWhenFlushed {
                close()
            }
        } else if outboxStart > 256 * 1024 {
            outbox.removeFirst(outboxStart)
            outboxStart = 0
        }
    }

    /// One successful read per turn; buffered frames remain available without another EVFILT_READ.
    func receive() {
        guard !isClosed, !readEnded else { return }
        let capacity = readBuffer.count
        for _ in 0 ..< 4 {
            let count = read(descriptor, &readBuffer, capacity)
            if count > 0 {
                decoder.append(readBuffer[0 ..< count])
                bufferedCount += count
                needsService = true
                return
            }
            if count < 0, errno == EINTR {
                continue
            }
            if count < 0, errno == EAGAIN {
                return
            }
            if count == 0 {
                readEnded = true
                needsService = true
            } else {
                close()
            }
            return
        }
    }

    func didDecode(_ frame: HostFrame) {
        bufferedCount -= HostFrame.headerSize + frame.payload.count
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        needsService = false
        Darwin.close(descriptor)
    }
}
