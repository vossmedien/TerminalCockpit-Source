import Darwin
import Foundation
import os

/// The one SSH connection to the other Mac (ADR 0063): `-L` brings its host socket here, `-R`
/// brings this Mac's relay socket there. No port is opened; only this Mac connects to the other.
/// A lost connection is rebuilt on the next `ensure`; sessions keep running on the other Mac and
/// their tiles' stand-ins reconnect on their own.
public final class RemoteHostLink: @unchecked Sendable {
    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "RemoteHost")
    public let site: RemoteHostSite
    private let runner: RemoteCommandRunner
    private let lock = NSLock()
    private let establishing = NSLock()
    private var tunnel: Process?

    public init(site: RemoteHostSite) {
        self.site = site
        runner = RemoteCommandRunner(site: site)
    }

    public var isConnected: Bool {
        lock.withLock { tunnel?.isRunning == true } && FileManager.default.fileExists(atPath: site.localHostSocket)
    }

    /// Starts the remote host when it is not running and makes sure the tunnel stands.
    public func ensure() throws {
        // One setup at a time, waiting included: a second caller then finds the tunnel standing.
        try establishing.withLock { try establish() }
    }

    private func establish() throws {
        try lock.withLock {
            if tunnel?.isRunning == true, FileManager.default.fileExists(atPath: site.localHostSocket) {
                return
            }
            tunnel?.terminate()
            tunnel = nil
            try prepareLocalDirectory()
            endEarlierTunnel()
            try prepareRemote()
            // ssh leaves the `-L` socket file behind; a stale one would look connected too early.
            unlink(site.localHostSocket)
            tunnel = try startTunnel()
        }
        try waitForSocket()
    }

    /// Starts the host there right before a session starts or reattaches, and waits until it
    /// answers. The host ends a minute after its last session, and the agent does not run at
    /// load, so a tunnel that is up says nothing about the host behind it. The start is repeated
    /// while the host does not answer: one that was just ending still counts as running.
    public func wakeHost() throws {
        _ = try runner.remote(
            """
            i=0
            while [ $i -lt 150 ]; do
              TERMINAL_COCKPIT_PTY_HOST_DIR="$2" "$3" list >/dev/null 2>&1 && exit 0
              [ $((i % 10)) -eq 0 ] && { launchctl kickstart "gui/$(id -u)/$1" >/dev/null 2>&1 || exit 3; }
              i=$((i + 1)); sleep 0.1
            done
            exit 4
            """,
            [site.launchAgentLabel, site.remoteHostDirectory, site.remoteRelayExecutable],
        )
    }

    public func stop() {
        lock.withLock {
            tunnel?.terminate()
            tunnel = nil
        }
    }

    private func prepareLocalDirectory() throws {
        try FileManager.default.createDirectory(
            atPath: site.localDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: site.localDirectory)
    }

    /// sshd never unlinks a stale `-R` socket, so a reconnect would fail on it; the host may have
    /// ended after its last session, and the agent in the GUI session starts it again.
    private func prepareRemote() throws {
        try runner.remote(
            """
            umask 077; mkdir -p "$1" "$2" && rm -f "$3" && \
            launchctl kickstart "gui/$(id -u)/$4" >/dev/null 2>&1; exit 0
            """,
            [site.remoteDirectory, site.remoteHostDirectory, site.remoteRelaySocket, site.launchAgentLabel],
        )
    }

    private func startTunnel() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-N", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes", "-o", "ControlMaster=no",
            "-o", "ControlPath=none", "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3",
            "-o", "StreamLocalBindUnlink=yes", "-o", "ConnectTimeout=8",
            "-L", "\(site.localHostSocket):\(site.remoteHostSocket)",
            "-R", "\(site.remoteRelaySocket):\(site.localRelaySocket)",
            site.destination,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let name = site.name
        process.terminationHandler = { ended in
            Self.logger.notice("tunnel to \(name, privacy: .public) ended (\(ended.terminationStatus))")
        }
        try process.run()
        try? String(process.processIdentifier).write(toFile: pidFile, atomically: true, encoding: .utf8)
        Self.logger.notice("tunnel to \(name, privacy: .public) pid \(process.processIdentifier)")
        return process
    }

    private var pidFile: String {
        site.localDirectory + "/tunnel.pid"
    }

    /// A tunnel of an earlier app run outlives it; it is ended so only one forwards the sockets.
    private func endEarlierTunnel() {
        guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return }
        let executable = String(bytes: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
        let forward = site.localHostSocket + ":" + site.remoteHostSocket
        guard executable == "/usr/bin/ssh", Self.arguments(of: pid)?.contains(forward) == true else { return }
        kill(pid, SIGTERM)
    }

    /// The command line of `pid`, read with `KERN_PROCARGS2`.
    private static func arguments(of pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        let count = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        let fields = buffer[4 ..< size].split(separator: 0, omittingEmptySubsequences: true)
        // The first field is the executable path; argv follows.
        return fields.dropFirst().prefix(Int(count)).compactMap { String(bytes: $0, encoding: .utf8) }
    }

    private func waitForSocket() throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if isConnected {
                return
            }
            guard lock.withLock({ tunnel?.isRunning == true }) else { break }
            usleep(50000)
        }
        // `terminationStatus` of a running task raises; a tunnel that never brought the socket ends here.
        let status: Int32 = lock.withLock {
            guard let tunnel else { return -1 }
            if tunnel.isRunning {
                tunnel.terminate()
                return -1
            }
            return tunnel.terminationStatus
        }
        throw RemoteCommandError(command: "ssh tunnel", status: status)
    }
}
