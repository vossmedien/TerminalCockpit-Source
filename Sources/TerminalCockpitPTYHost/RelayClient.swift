import Darwin
import Foundation
import TerminalHostProtocol

/// `relay <name>` (ADR 0063): stands in on the remote Mac for a command the app registered for this
/// session, such as its MCP tools, a hook or the status line. The command runs on the app's Mac with
/// its original environment; this process passes stdin and stdout through the reverse tunnel and
/// ends with the command's exit status. Socket and token come from the session's environment only.
enum RelayClient {
    static func run(name: String) -> Never {
        signal(SIGPIPE, SIG_IGN)
        let environment = ProcessInfo.processInfo.environment
        guard HostRelay.isValidName(name), let path = environment[HostRelay.socketVariable],
              let token = environment[HostRelay.tokenVariable], !token.isEmpty
        else { AttachClient.fail("Relay ohne Sitzung.") }
        var decoder = HostFrameDecoder()
        let socket: Int32
        do {
            socket = try HostSocket.connect(path: path, timeout: 10)
            try HostSocket.writeAll(socket, HostFrame.control(HostRelayRequest(token: token, name: name)).encoded)
            let reply = try HostSocket.readFrame(socket, decoder: &decoder).decode(HostRelayResponse.self)
            guard reply.error == nil else { AttachClient.fail("Relay abgelehnt.") }
            HostSocket.setTimeout(socket, 0)
        } catch {
            AttachClient.fail("Cockpit nicht erreichbar.")
        }
        pump(socket: socket, decoder: &decoder)
    }

    /// Passes one read of stdin on; false after its end, which goes on as an empty input frame so
    /// the command sees EOF on its own stdin. A command that needs no input (`cockpit-sync`) may have
    /// answered and closed already: then input just ends, and its exit frame is still read.
    private static func forwardInput(to socket: Int32, chunk: inout [UInt8]) -> Bool {
        let count = read(STDIN_FILENO, &chunk, chunk.count)
        if count < 0, errno == EINTR {
            return true
        }
        let payload = count > 0 ? Array(chunk[0 ..< count]) : []
        guard (try? HostSocket.writeAll(socket, HostFrame(kind: .input, payload: payload).encoded)) != nil else {
            return false
        }
        return count > 0
    }

    private static func pump(socket: Int32, decoder: inout HostFrameDecoder) -> Never {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        var inputOpen = true
        while true {
            while let frame = try? decoder.next() {
                switch frame.kind {
                case .output:
                    guard (try? HostSocket.writeAll(STDOUT_FILENO, frame.payload)) != nil else { exit(1) }
                case .exit:
                    AttachClient.finish(status: frame.exitStatus ?? 0)
                case .control, .input, .resize:
                    continue
                }
            }
            var descriptors = [
                pollfd(fd: inputOpen ? STDIN_FILENO : -1, events: Int16(POLLIN), revents: 0),
                pollfd(fd: socket, events: Int16(POLLIN), revents: 0),
            ]
            _ = poll(&descriptors, 2, -1)
            if inputOpen, descriptors[0].revents != 0 {
                inputOpen = forwardInput(to: socket, chunk: &chunk)
            }
            if descriptors[1].revents != 0 {
                let count = read(socket, &chunk, chunk.count)
                if count == 0 || (count < 0 && errno != EINTR && errno != EAGAIN) {
                    exit(1)
                }
                if count > 0 {
                    decoder.append(chunk[0 ..< count])
                }
            }
        }
    }
}
