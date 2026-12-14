import Darwin
import Foundation
import TerminalHostProtocol

/// One relayed command: runs it here with its registered environment, passes stdin and stdout
/// between it and the connection, and ends with its wait status. When the remote caller goes
/// away (Claude ended a hook after its timeout), the command is ended too.
struct RemoteRelayExecution {
    let command: RemoteRelayCommand
    let connection: Int32
    var decoder: HostFrameDecoder

    func run() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.environment = command.environment
        process.currentDirectoryURL = URL(fileURLWithPath: command.directory, isDirectory: true)
        let input = Pipe()
        let output = Pipe()
        do {
            guard input.hasHandles, output.hasHandles else { throw POSIXError(.EMFILE) }
            // A command that ends before reading its input must not end the app with SIGPIPE.
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
        } catch {
            RemoteCallbackServer.logger.error("relay \(command.name, privacy: .public) did not start")
            _ = try? HostSocket.writeAll(connection, HostFrame.exit(status: 127 << 8).encoded)
            return
        }
        let inputDone = DispatchSemaphore(value: 0)
        let inputThread = Thread { [decoder, connection] in
            Self.forwardInput(from: connection, decoder: decoder, to: input.fileHandleForWriting, process: process)
            inputDone.signal()
        }
        inputThread.start()
        forwardOutput(from: output.fileHandleForReading, process: process)
        process.waitUntilExit()
        let status = process.terminationReason == .uncaughtSignal
            ? process.terminationStatus : process.terminationStatus << 8
        _ = try? HostSocket.writeAll(connection, HostFrame.exit(status: status).encoded)
        // Wakes the input thread's read so it ends with this connection; the caller closes the
        // descriptor only after that, so a reused number never feeds another connection.
        shutdown(connection, SHUT_RDWR)
        inputDone.wait()
    }

    /// Passes the command's stdout on until it ends; a caller gone away ends the command.
    private func forwardOutput(from reader: FileHandle, process: Process) {
        while true {
            let chunk = reader.availableData
            guard !chunk.isEmpty else { return }
            guard (try? HostSocket.writeAll(connection, HostFrame(kind: .output, payload: Array(chunk)).encoded))
                != nil else {
                process.terminate()
                return
            }
        }
    }

    private static func forwardInput(
        from connection: Int32, decoder: HostFrameDecoder, to stdin: FileHandle, process: Process,
    ) {
        var decoder = decoder
        var open = true
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            while let frame = try? decoder.next() {
                guard frame.kind == .input, open else { continue }
                if frame.payload.isEmpty {
                    try? stdin.close()
                    open = false
                } else if (try? stdin.write(contentsOf: frame.payload)) == nil {
                    open = false
                }
            }
            let count = read(connection, &chunk, chunk.count)
            if count < 0, errno == EINTR {
                continue
            }
            guard count > 0 else {
                if open {
                    try? stdin.close()
                }
                if process.isRunning {
                    process.terminate()
                }
                return
            }
            decoder.append(chunk[0 ..< count])
        }
    }
}
