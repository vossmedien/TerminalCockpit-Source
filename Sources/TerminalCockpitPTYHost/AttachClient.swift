import Darwin
import Foundation
import TerminalHostProtocol

/// Runs inside a tile's terminal and connects it to one session of the host: bytes pass through
/// unchanged in both directions, size changes are forwarded, and the process's exit status
/// becomes this client's own, so the tile sees the agent end as before.
///
/// For a session on another Mac (ADR 0063) the client `reconnects`: a lost tunnel does not end the
/// tile. It attaches again from the last byte it wrote, so output is neither lost nor repeated, and
/// only the host's answer that the session is gone ends it. Stdin is not read meanwhile, so typed
/// bytes wait in the terminal instead of being dropped.
enum AttachClient {
    private struct Stream {
        let paths: HostPaths
        let key: String
        var offset: UInt64
        var socket: Int32 = -1
        var decoder = HostFrameDecoder()
    }

    private enum Outcome {
        case attached, unreachable, gone
    }

    static func run(paths: HostPaths, key: String, offset: UInt64, reconnects: Bool = false) -> Never {
        signal(SIGPIPE, SIG_IGN)
        signal(SIGWINCH, SIG_IGN)
        var stream = Stream(paths: paths, key: key, offset: offset)
        switch attach(&stream) {
        case .attached: break
        case .unreachable: fail("Terminal-Host nicht erreichbar.")
        case .gone: fail("Die Sitzung ist im Terminal-Host nicht mehr vorhanden.")
        }
        makeRaw(STDIN_FILENO)
        var lastSize = TerminalControl.size(STDIN_FILENO)
        while true {
            pump(&stream, lastSize: &lastSize)
            close(stream.socket)
            guard reconnects else { exit(1) }
            reconnect(&stream)
        }
    }

    /// Connects and sends the attach request; the reply's trailing bytes stay in the decoder.
    private static func attach(_ stream: inout Stream) -> Outcome {
        let socket: Int32
        do {
            socket = try HostSocket.connect(path: stream.paths.socket, timeout: 10)
        } catch {
            return .unreachable
        }
        var request = HostRequest(operation: .attach, key: stream.key)
        request.offset = stream.offset
        let size = TerminalControl.size(STDIN_FILENO)
        request.columns = size?.columns
        request.rows = size?.rows
        var decoder = HostFrameDecoder()
        guard (try? HostSocket.writeAll(socket, HostFrame.control(request).encoded)) != nil,
              let reply = try? HostSocket.readFrame(socket, decoder: &decoder),
              let response = try? reply.decode(HostResponse.self) else {
            close(socket)
            return .unreachable
        }
        guard response.error == nil else {
            close(socket)
            return .gone
        }
        HostSocket.setTimeout(socket, 0)
        // The ring may have dropped output since; the host replays from here, so counting goes on from it.
        stream.offset = response.offset ?? stream.offset
        stream.socket = socket
        stream.decoder = decoder
        return .attached
    }

    private static func reconnect(_ stream: inout Stream) {
        var delay: useconds_t = 500_000
        while true {
            usleep(delay)
            switch attach(&stream) {
            case .attached: return
            case .gone: fail("Die Sitzung ist im Terminal-Host nicht mehr vorhanden.")
            case .unreachable: delay = min(delay * 2, 5_000_000)
            }
        }
    }

    /// Moves bytes until the connection ends; the agent's exit ends the process instead.
    private static func pump(_ stream: inout Stream, lastSize: inout (columns: Int, rows: Int)?) {
        guard let kq = try? AttachKqueue.open(input: STDIN_FILENO, socket: stream.socket) else { return }
        defer { close(kq) }
        guard forwardResizeIfChanged(to: stream.socket, lastSize: &lastSize) else { return }
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            guard (try? drainFrames(&stream)) != nil,
                  let events = AttachKqueue.wait(kq: kq, input: STDIN_FILENO, socket: stream.socket),
                  handleEvents(events, stream: &stream, lastSize: &lastSize, chunk: &chunk)
            else { return }
        }
    }

    private static func handleEvents(
        _ events: AttachEvents, stream: inout Stream, lastSize: inout (columns: Int, rows: Int)?, chunk: inout [UInt8],
    ) -> Bool {
        if events.resized, !forwardResizeIfChanged(to: stream.socket, lastSize: &lastSize) {
            return false
        }
        if events.inputReadable {
            guard forwardInput(to: stream.socket, chunk: &chunk) else { return false }
        } else if events.inputEOF {
            exit(0)
        }
        return events.socketReadable ? readSocket(&stream, chunk: &chunk) : !events.socketEOF
    }

    private static func forwardResizeIfChanged(to socket: Int32, lastSize: inout (columns: Int, rows: Int)?) -> Bool {
        guard let size = TerminalControl.size(STDIN_FILENO), size != lastSize ?? (0, 0) else { return true }
        lastSize = size
        let frame = HostFrame.resize(columns: size.columns, rows: size.rows)
        return (try? HostSocket.writeAll(socket, frame.encoded)) != nil
    }

    private static func readSocket(_ stream: inout Stream, chunk: inout [UInt8]) -> Bool {
        let count = read(stream.socket, &chunk, chunk.count)
        if count == 0 || (count < 0 && errno != EINTR && errno != EAGAIN) {
            return false
        }
        if count > 0 {
            stream.decoder.append(chunk[0 ..< count])
        }
        return true
    }

    /// Passes one read of the tile's input on; the tile's end ends this client, a lost connection
    /// returns false.
    private static func forwardInput(to socket: Int32, chunk: inout [UInt8]) -> Bool {
        let count = read(STDIN_FILENO, &chunk, chunk.count)
        if count <= 0, !(count < 0 && errno == EINTR) {
            exit(0)
        }
        guard count > 0 else { return true }
        let frame = HostFrame(kind: .input, payload: Array(chunk[0 ..< count]))
        return (try? HostSocket.writeAll(socket, frame.encoded)) != nil
    }

    private static func drainFrames(_ stream: inout Stream) throws {
        while let frame = try stream.decoder.next() {
            switch frame.kind {
            case .output:
                try HostSocket.writeAll(STDOUT_FILENO, frame.payload)
                stream.offset += UInt64(frame.payload.count)
            case .exit:
                finish(status: frame.exitStatus ?? 0)
            case .control, .input, .resize:
                continue
            }
        }
    }

    /// Ends with the same outcome as the agent: its exit code, or the signal that ended it.
    static func finish(status: Int32) -> Never {
        let signalNumber = status & 0x7F
        if signalNumber != 0, signalNumber != 0x7F {
            signal(signalNumber, SIG_DFL)
            kill(getpid(), signalNumber)
        }
        exit((status >> 8) & 0xFF)
    }

    private static func makeRaw(_ descriptor: Int32) {
        var settings = termios()
        guard tcgetattr(descriptor, &settings) == 0 else { return }
        cfmakeraw(&settings)
        tcsetattr(descriptor, TCSANOW, &settings)
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\r\n").utf8))
        exit(1)
    }
}

struct AttachEvents: Equatable {
    var inputReadable = false
    var inputEOF = false
    var socketReadable = false
    var socketEOF = false
    var resized = false
}

/// Zero-Hz kqueue waiter for attach stdin, host socket and `SIGWINCH`.
enum AttachKqueue {
    typealias KernelEvent = Darwin.kevent

    static func open(input: Int32, socket: Int32, signalNumber: Int32 = SIGWINCH) throws -> Int32 {
        signal(signalNumber, SIG_IGN)
        let kq = kqueue()
        guard kq >= 0 else { throw HostSocketError.system("kqueue", errno) }
        _ = fcntl(kq, F_SETFD, FD_CLOEXEC)
        do {
            try register(kq: kq, input: input, socket: socket, signalNumber: signalNumber)
            return kq
        } catch {
            close(kq)
            throw error
        }
    }

    static func wait(
        kq: Int32, input: Int32, socket: Int32, signalNumber: Int32 = SIGWINCH, timeout: timespec? = nil,
    ) -> AttachEvents? {
        withUnsafeTemporaryAllocation(of: KernelEvent.self, capacity: 4) { buffer in
            let count = pollEvents(kq: kq, buffer: buffer, timeout: timeout)
            guard count >= 0 else { return nil }
            return decode(buffer[0 ..< count], input: input, socket: socket, signalNumber: signalNumber)
        }
    }

    static func decode(
        _ events: some Sequence<KernelEvent>, input: Int32, socket: Int32, signalNumber: Int32 = SIGWINCH,
    ) -> AttachEvents {
        var result = AttachEvents()
        for event in events {
            apply(event, input: input, socket: socket, signalNumber: signalNumber, into: &result)
        }
        return result
    }

    private static func register(kq: Int32, input: Int32, socket: Int32, signalNumber: Int32) throws {
        let flags = UInt16(EV_ADD | EV_ENABLE | EV_RECEIPT)
        let sig = UInt(signalNumber)
        var changes = [
            KernelEvent(ident: UInt(input), filter: Int16(EVFILT_READ), flags: flags, fflags: 0, data: 0, udata: nil),
            KernelEvent(ident: UInt(socket), filter: Int16(EVFILT_READ), flags: flags, fflags: 0, data: 0, udata: nil),
            KernelEvent(ident: sig, filter: Int16(EVFILT_SIGNAL), flags: flags, fflags: 0, data: 0, udata: nil),
        ]
        var receipts = Array(repeating: KernelEvent(), count: changes.count)
        while true {
            let count = kevent(kq, &changes, Int32(changes.count), &receipts, Int32(receipts.count), nil)
            if count < 0, errno == EINTR {
                continue
            }
            guard count == changes.count else { throw HostSocketError.system("kevent", errno) }
            if let failed = receipts.first(where: { $0.data != 0 }) {
                throw HostSocketError.system("kevent", Int32(failed.data))
            }
            return
        }
    }

    private static func pollEvents(
        kq: Int32, buffer: UnsafeMutableBufferPointer<KernelEvent>, timeout: timespec?,
    ) -> Int {
        let capacity = Int32(buffer.count)
        while true {
            let count: Int32 = if var mutableTimeout = timeout {
                withUnsafePointer(to: &mutableTimeout) {
                    kevent(kq, nil, 0, buffer.baseAddress, capacity, $0)
                }
            } else {
                kevent(kq, nil, 0, buffer.baseAddress, capacity, nil)
            }
            if count < 0, errno == EINTR {
                continue
            }
            return Int(count)
        }
    }

    private static func apply(
        _ event: KernelEvent, input: Int32, socket: Int32, signalNumber: Int32, into result: inout AttachEvents,
    ) {
        if event.filter == Int16(EVFILT_SIGNAL), Int32(event.ident) == signalNumber {
            result.resized = true
            return
        }
        guard event.filter == Int16(EVFILT_READ) else { return }
        let failed = (event.flags & UInt16(EV_ERROR)) != 0
        let eof = (event.flags & UInt16(EV_EOF)) != 0
        let readable = !failed && (event.data > 0 || !eof)
        let ended = failed || eof
        if Int32(event.ident) == input {
            result.inputReadable = readable
            result.inputEOF = ended
        } else if Int32(event.ident) == socket {
            result.socketReadable = readable
            result.socketEOF = ended
        }
    }
}
