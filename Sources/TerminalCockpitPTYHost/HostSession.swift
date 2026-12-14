import Darwin
import Foundation
import OSLog
import TerminalHostProtocol

/// One agent process on a pseudo terminal owned by the host.
final class HostSession {
    var key: String
    let processIdentifier: pid_t
    let primary: Int32
    private(set) var ring = OutputRing()
    /// The attach connection currently showing this session.
    var client: HostConnection?
    private(set) var exitStatus: Int32?
    private(set) var primaryClosed = false
    /// One wire frame fits; the server stops decoding/receiving this client until it drains.
    static let inputLimit = HostFrame.maximumPayload
    static let ioBudget = 64 * 1024
    private var input: [UInt8] = []
    private var inputStart = 0
    private var readBuffer = [UInt8](repeating: 0, count: HostSession.ioBudget)
    private(set) var inputFailed = false

    var pendingInputCount: Int {
        input.count - inputStart
    }

    var wantsInputWrite: Bool {
        pendingInputCount > 0 && !inputFailed && !primaryClosed
    }

    /// A stop was requested; `open` with the same key starts a new process instead.
    var isStopping = false

    private init(key: String, processIdentifier: pid_t, primary: Int32) {
        self.key = key
        self.processIdentifier = processIdentifier
        self.primary = primary
    }

    var isRunning: Bool {
        exitStatus == nil
    }

    /// Starts the process through the host's own `exec` mode, which takes the terminal as its
    /// controlling terminal before it replaces itself with the requested program.
    static func spawn(_ request: HostRequest, key: String, hostExecutable: String) throws -> HostSession {
        guard let executable = request.executable, let directory = request.directory else {
            throw HostSessionError.incompleteRequest
        }
        var primary: Int32 = -1
        var secondary: Int32 = -1
        var size = winsize(
            ws_row: UInt16(clamping: max(1, request.rows ?? 40)), ws_col: UInt16(clamping: max(
                1,
                request.columns ?? 120,
            )),
            ws_xpixel: 0, ws_ypixel: 0,
        )
        guard openpty(&primary, &secondary, nil, nil, &size) == 0
        else { throw HostSessionError.system("openpty", errno) }
        defer { close(secondary) }
        let name = (executable as NSString).lastPathComponent
        let argv = [hostExecutable, "exec", executable, name] + (request.arguments ?? [])
        do {
            let pid = try launch(
                argv: argv,
                environment: request.environment ?? [],
                directory: directory,
                secondary: secondary,
            )
            _ = fcntl(primary, F_SETFD, FD_CLOEXEC)
            HostSocket.setNonBlocking(primary)
            return HostSession(
                key: key,
                processIdentifier: pid,
                primary: primary,
            )
        } catch {
            close(primary)
            throw error
        }
    }

    private static func launch(
        argv: [String],
        environment: [String],
        directory: String,
        secondary: Int32,
    ) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        for target in 0 ... 2 {
            posix_spawn_file_actions_adddup2(&actions, secondary, Int32(target))
        }
        // The `_np` form is the same call before macOS 26; an older remote site runs this host too.
        if #available(macOS 26, *) {
            posix_spawn_file_actions_addchdir(&actions, directory)
        } else {
            posix_spawn_file_actions_addchdir_np(&actions, directory)
        }
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK),
        )
        var all = sigset_t()
        sigfillset(&all)
        posix_spawnattr_setsigdefault(&attributes, &all)
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attributes, &none)
        var pid: pid_t = 0
        let result = withCStrings(argv) { argvPointer in
            withCStrings(environment) { envPointer in
                posix_spawn(&pid, argv[0], &actions, &attributes, argvPointer, envPointer)
            }
        }
        guard result == 0 else { throw HostSessionError.system("posix_spawn", result) }
        return pid
    }

    /// Reads what the process wrote; returns the new bytes, empty when nothing was ready.
    func readOutput() -> [UInt8] {
        guard !primaryClosed else { return [] }
        var collected: [UInt8] = []
        let capacity = readBuffer.count
        while collected.count < 1024 * 1024 {
            let count = read(primary, &readBuffer, capacity)
            if count > 0 {
                collected.append(contentsOf: readBuffer[0 ..< count])
                continue
            }
            if count == 0 || (errno != EAGAIN && errno != EINTR) {
                closePrimary()
            }
            break
        }
        if !collected.isEmpty {
            ring.append(collected[...])
        }
        return collected
    }

    /// Accept bytes in FIFO order. Overflow or a failed terminal is an explicit caller error.
    func enqueueInput(_ bytes: [UInt8]) -> Bool {
        guard !primaryClosed, !inputFailed, bytes.count <= Self.inputLimit - pendingInputCount else { return false }
        if pendingInputCount == 0 {
            input.removeAll(keepingCapacity: input.count < 256 * 1024)
            inputStart = 0
        } else if inputStart > 256 * 1024 {
            input.removeFirst(inputStart)
            inputStart = 0
        }
        input += bytes
        return true
    }

    /// Finite non-blocking work; EAGAIN preserves every remaining byte for the next POLLOUT.
    func flushInput() -> Bool {
        guard wantsInputWrite else { return !inputFailed }
        var remaining = Self.ioBudget
        for _ in 0 ..< 4 where pendingInputCount > 0 && remaining > 0 {
            let count = min(pendingInputCount, remaining)
            let written = input.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                return write(primary, base + inputStart, count)
            }
            if written > 0 {
                inputStart += written
                remaining -= written
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN {
                return true
            } else {
                inputFailed = true
                return false
            }
        }
        if pendingInputCount == 0 {
            input.removeAll(keepingCapacity: input.count < 256 * 1024)
            inputStart = 0
        } else if inputStart > 256 * 1024 {
            input.removeFirst(inputStart)
            inputStart = 0
        }
        return true
    }

    func resize(columns: Int, rows: Int) {
        TerminalControl.setSize(primary, columns: columns, rows: rows)
    }

    /// Signals the whole process group, as closing a terminal would.
    func signal(_ value: Int32) {
        if kill(-processIdentifier, value) != 0 {
            kill(processIdentifier, value)
        }
    }

    /// Collects the exit status without blocking.
    func pollExit() -> Bool {
        guard exitStatus == nil else { return false }
        var status: Int32 = 0
        let result = waitpid(processIdentifier, &status, WNOHANG)
        guard result == processIdentifier || (result < 0 && errno == ECHILD) else { return false }
        exitStatus = result < 0 ? 0 : status
        return true
    }

    func closePrimary() {
        guard !primaryClosed else { return }
        primaryClosed = true
        if pendingInputCount > 0 {
            inputFailed = true
            let unsentCount = pendingInputCount
            HostServer.logger.error("terminal closed with pending input bytes \(unsentCount, privacy: .public)")
        }
        close(primary)
    }
}

enum HostSessionError: Error, CustomStringConvertible {
    case incompleteRequest
    case system(String, Int32)

    var description: String {
        switch self {
        case .incompleteRequest: "incomplete request"
        case let .system(call, code): "\(call) failed: \(String(cString: strerror(code)))"
        }
    }
}

/// Runs `body` with a NULL-terminated C string array.
func withCStrings<Result>(_ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> Result) -> Result {
    var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    pointers.append(nil)
    defer { pointers.forEach { free($0) } }
    return body(pointers)
}
