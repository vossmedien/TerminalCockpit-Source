import Darwin
import Foundation
import TerminalHostProtocol

/// Keeps tile processes alive across restarts of the app (ADR 0028).
///
/// `serve` runs the host, `attach <key> <offset>` connects a tile's terminal to a session, and
/// `exec <path> <argv0> [args…]` is the host's own launcher for a new session process.
/// `relay <name>` stands in for a command the app runs for a session on another Mac (ADR 0063).
///
/// A tile showing a session on another Mac runs this client under the remote process's own
/// command line, so the app's checks of a tile's argv and folder hold for it (ADR 0063). It then
/// takes key and offset from `attachKeyVariable`/`attachOffsetVariable` instead of its arguments.
@main
enum TerminalCockpitPTYHostMain {
    static let attachKeyVariable = "TERMINAL_COCKPIT_ATTACH_KEY"
    static let attachOffsetVariable = "TERMINAL_COCKPIT_ATTACH_OFFSET"
    static let attachReconnectVariable = "TERMINAL_COCKPIT_ATTACH_RECONNECT"

    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let paths = environmentPaths()
        let environment = ProcessInfo.processInfo.environment
        if arguments.first != "exec", let key = environment[attachKeyVariable], !key.isEmpty {
            AttachClient.run(
                paths: paths, key: key, offset: environment[attachOffsetVariable].flatMap(UInt64.init) ?? 0,
                reconnects: environment[attachReconnectVariable] == "1",
            )
        }
        switch arguments.first {
        case "relay" where arguments.count == 2:
            RelayClient.run(name: arguments[1])
        case "serve":
            serve(paths: paths)
        case "attach" where arguments.count >= 2:
            AttachClient.run(
                paths: paths,
                key: arguments[1],
                offset: arguments.count > 2 ? UInt64(arguments[2]) ?? 0 : 0,
            )
        case "list":
            list(paths: paths)
        case "exec" where arguments.count >= 3:
            execute(path: arguments[1], argv: Array(arguments.dropFirst(2)))
        default:
            FileHandle.standardError
                .write(Data("usage: TerminalCockpitPTYHost serve | list | attach <key> [offset] | relay <name>\n".utf8))
            exit(64)
        }
    }

    private static func environmentPaths() -> HostPaths {
        if let directory = ProcessInfo.processInfo.environment["TERMINAL_COCKPIT_PTY_HOST_DIR"], !directory.isEmpty {
            return HostPaths(directory: directory)
        }
        return .standard
    }

    private static func serve(paths: HostPaths) {
        do {
            try paths.prepare()
        } catch {
            exit(1)
        }
        let lock = open(paths.lock, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            // Another host owns the socket.
            exit(0)
        }
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        do {
            try HostServer(paths: paths, hostExecutable: executable).run()
        } catch {
            HostServer.logger.error("host could not start: \(String(describing: error), privacy: .public)")
            exit(1)
        }
        unlink(paths.socket)
    }

    /// Prints the running sessions as JSON, for diagnostics and the restart check.
    private static func list(paths: HostPaths) {
        do {
            let socket = try HostSocket.connect(path: paths.socket, timeout: 2)
            defer { close(socket) }
            try HostSocket.writeAll(socket, HostFrame.control(HostRequest(operation: .list)).encoded)
            var decoder = HostFrameDecoder()
            let response = try HostSocket.readFrame(socket, decoder: &decoder).decode(HostResponse.self)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try FileHandle.standardOutput.write(encoder.encode(response.sessions ?? []))
            FileHandle.standardOutput.write(Data("\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("no PTY host running\n".utf8))
            exit(1)
        }
    }

    /// Runs in the new session process: takes the terminal on stdin as controlling terminal and
    /// replaces itself with the program, so the process keeps the PID the host reported.
    private static func execute(path: String, argv: [String]) -> Never {
        _ = TerminalControl.makeControllingTerminal(STDIN_FILENO)
        withCStrings(argv) { pointers in
            _ = execv(path, pointers)
        }
        FileHandle.standardError.write(Data("exec \(path): \(String(cString: strerror(errno)))\r\n".utf8))
        exit(127)
    }
}
