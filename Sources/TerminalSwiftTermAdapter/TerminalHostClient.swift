import Darwin
import Foundation
import OSLog
import TerminalHostProtocol

/// The app's side of the persistent PTY host (ADR 0028): starts the host when needed and opens,
/// signals and lists its sessions over short control connections.
public struct TerminalHostClient: Sendable {
    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "PTYHostClient")
    /// The host's answer to an open it did not spawn (`HostServer+Requests`), with the ticket's state.
    static let noSpawnAnswer = "start waiting for host resources"

    public struct OpenResult: Equatable, Sendable {
        public let processIdentifier: Int32
        public let reattached: Bool
        public let offset: UInt64
        public let replay: [UInt8]
        /// The replay still on the answering connection, for a background reader (TC#84); then
        /// `replay` is empty. Not part of the equality: it is a transport, not a result.
        let pendingReplay: HostPendingReplay?

        init(
            processIdentifier: Int32, reattached: Bool, offset: UInt64, replay: [UInt8],
            pendingReplay: HostPendingReplay? = nil,
        ) {
            self.processIdentifier = processIdentifier
            self.reattached = reattached
            self.offset = offset
            self.replay = replay
            self.pendingReplay = pendingReplay
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.processIdentifier == rhs.processIdentifier && lhs.reattached == rhs.reattached
                && lhs.offset == rhs.offset && lhs.replay == rhs.replay
        }
    }

    /// The protocol-v2 socket attachment (ADR 0038, Stufe 5), read by `bundled()`: on while the
    /// key is missing (TC#83); `defaults write de.exampleorg.TerminalCockpit
    /// cockpit.terminal.host-direct-stream -bool false` runs the attach client again from the
    /// next tile start. The output scheduler, keystroke path and total limit of TC#82 apply only
    /// to the direct stream.
    public static let directStreamKey = "cockpit.terminal.host-direct-stream"
    /// Reattaching off the main actor (TC#84), read by `bundled()`: on while the key is missing;
    /// `-bool false` connects, attaches and parses the replay on the main actor again.
    public static let backgroundAttachKey = "cockpit.terminal.background-attach"

    public let executable: URL
    public let paths: HostPaths
    let timeout: TimeInterval
    /// Tiles subscribe over the host socket instead of running the attach client in a second PTY.
    public let usesDirectStream: Bool
    /// A direct stream or a remote tile attaches and receives its replay off the main actor (TC#84).
    public let attachesInBackground: Bool
    /// Tests give a host their own attach queue; nil uses `TerminalAttachQueue.shared`.
    var attachQueue: TerminalAttachQueue?
    /// False for the host of another Mac (ADR 0063): an unreachable socket is never answered with a
    /// local host, because that would start the session's process on the wrong Mac.
    public let launchesHost: Bool

    public init(
        executable: URL, paths: HostPaths = .standard, timeout: TimeInterval = 2, usesDirectStream: Bool = false,
        attachesInBackground: Bool = false, launchesHost: Bool = true,
    ) {
        self.executable = executable
        self.paths = paths
        self.timeout = timeout
        self.usesDirectStream = usesDirectStream
        self.attachesInBackground = attachesInBackground
        self.launchesHost = launchesHost
    }

    /// The helper inside the app bundle, if this build ships it.
    public static func bundled(_ bundle: Bundle = .main) -> Self? {
        let url = bundle.bundleURL.appendingPathComponent("Contents/Helpers/TerminalCockpitPTYHost")
        // A retained host can serve over a hundred PTYs during app startup. Keep the control
        // request bounded, but allow a busy service cycle to finish before declaring restore lost.
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return Self(
            executable: url, timeout: 8, usesDirectStream: usesDirectStream(),
            attachesInBackground: attachesInBackground(),
        )
    }

    /// Whether tiles subscribe over the host socket; a missing key means yes.
    public static func usesDirectStream(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: directStreamKey) == nil || defaults.bool(forKey: directStreamKey)
    }

    /// Whether a direct stream reattaches off the main actor; a missing key means yes.
    public static func attachesInBackground(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: backgroundAttachKey) == nil || defaults.bool(forKey: backgroundAttachKey)
    }

    /// Reattaching hands the replay to the background attach instead of reading it here. The host of
    /// another Mac attaches in the background without a direct stream.
    var defersReplay: Bool {
        attachesInBackground && (usesDirectStream || !launchesHost)
    }

    /// Returns the running process under `key`, or starts one with the given launch values.
    public func open(
        key: String, executable program: String, arguments: [String], environment: [String],
        directory: String, size: (columns: Int, rows: Int), orphanGrace: TimeInterval,
        startTicket: HostStartTicket? = nil,
    ) throws -> OpenResult {
        var request = HostRequest(operation: .open, key: key)
        request.executable = program
        request.arguments = arguments
        request.environment = environment
        request.directory = directory
        request.columns = size.columns
        request.rows = size.rows
        request.orphanGrace = orphanGrace
        request.startTicket = startTicket
        let socket = try connect(launching: true)
        let (response, body) = try exchange(request, owning: socket, deferringReplay: defersReplay)
        guard let pid = response.processIdentifier, pid > 0 else { throw HostClientError.rejected("no valid pid") }
        return OpenResult(
            processIdentifier: pid, reattached: response.reattached ?? false,
            offset: response.offset ?? 0, replay: body.bytes, pendingReplay: body.pending,
        )
    }

    /// With `process` the host signals only that child, in one step with its own lookup.
    public func signal(key: String, _ value: Int32, process: Int32? = nil) throws {
        var request = HostRequest(operation: .signal, key: key)
        request.signal = value
        request.expectedProcessIdentifier = process
        _ = try exchange(request, launching: false)
    }

    public func sessions() throws -> [HostSessionInfo] {
        try exchange(HostRequest(operation: .list), launching: false).0.sessions ?? []
    }

    /// The command a tile runs to show a session from `offset` on.
    public func attachCommand(
        key: String,
        offset: UInt64,
    ) -> (path: String, arguments: [String], environment: [String]) {
        let environment = [
            "TERM=xterm-256color", "LANG=\(ProcessInfo.processInfo.environment["LANG"] ?? "de_DE.UTF-8")",
            "TERMINAL_COCKPIT_PTY_HOST_DIR=\(paths.directory)",
        ]
        return (executable.path, ["attach", key, String(offset)], environment)
    }

    func exchange(_ request: HostRequest, launching: Bool) throws -> (HostResponse, [UInt8]) {
        let socket = try connect(launching: launching)
        defer { close(socket) }
        return try exchange(request, on: socket)
    }

    func exchange(_ request: HostRequest, on socket: Int32) throws -> (HostResponse, [UInt8]) {
        var decoder = HostFrameDecoder()
        let response = try exchangeControl(request, on: socket, decoder: &decoder)
        guard let length = response.replayLength else { return (response, []) }
        return try (response, HostPendingReplay.read(socket, decoder: &decoder, length: length))
    }

    /// The control reply only; a replay frame behind it stays unread in `decoder` and `socket`.
    func exchangeControl(
        _ request: HostRequest, on socket: Int32, decoder: inout HostFrameDecoder,
    ) throws -> HostResponse {
        guard HostSocket.peerIsCurrentUser(socket) else { throw HostSocketError.system("peer", EACCES) }
        try HostSocket.writeAll(socket, HostFrame.control(request).encoded)
        let frame = try HostSocket.readFrame(socket, decoder: &decoder)
        guard frame.kind == .control else { throw HostClientError.rejected("invalid response frame") }
        let response = try frame.decode(HostResponse.self)
        guard response.version == HostResponse.protocolVersion else {
            throw HostClientError.incompatibleVersion(response.version)
        }
        if let error = response.error {
            // A full host queues the start instead of spawning: that ticket is an admission, no failure.
            if let ticket = response.startTicket, ticket.state == .waiting {
                throw HostClientError.startWaiting(ticket)
            }
            // The same no-spawn answer with a reservation that expired before its begin (15 s, under load):
            // the host started nothing, so this is no unclear start (TC#97: 8141ae66 stayed unknown).
            if let ticket = response.startTicket, ticket.state == .cancelled, error == Self.noSpawnAnswer {
                throw HostClientError.startCancelled(ticket)
            }
            throw HostClientError.rejected(error)
        }
        return response
    }

    func connect(launching: Bool) throws -> Int32 {
        if let socket = try? HostSocket.connect(path: paths.socket, timeout: timeout) {
            return socket
        }
        guard launching, launchesHost else { throw HostClientError.unavailable }
        try launchHost()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let socket = try? HostSocket.connect(path: paths.socket, timeout: timeout) {
                return socket
            }
            usleep(20000)
        }
        throw HostClientError.unavailable
    }

    /// Starts the host in its own session so it outlives the app, with a minimal environment.
    private func launchHost() throws {
        try paths.prepare()
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let environment = [
            "HOME=\(NSHomeDirectory())", "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            "TERMINAL_COCKPIT_PTY_HOST_DIR=\(paths.directory)",
        ]
        var pid: pid_t = 0
        let result = Self.withCStrings([executable.path, "serve"]) { argv in
            Self.withCStrings(environment) { envp in
                posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp)
            }
        }
        guard result == 0 else { throw HostClientError.launchFailed(result) }
        Self.logger.notice("started PTY host pid \(pid, privacy: .public)")
    }

    private static func withCStrings<Result>(
        _ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> Result,
    ) -> Result {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        pointers.append(nil)
        defer { pointers.forEach { free($0) } }
        return body(pointers)
    }
}
