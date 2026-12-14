import Darwin
import Foundation

/// One `opencode serve --service` process as the startup sweep sees it. The listing is injectable so
/// the rule is testable without reading or touching real processes.
public struct OpenCodeServiceProcess: Equatable, Sendable {
    public let pid: Int32
    public let parentPID: Int32
    public let command: String
    public let workingDirectory: String
    /// Established TCP connections of the service. A tile, a lookup or the goal command holds one;
    /// a leftover from an earlier run holds none.
    public let clients: Int
    /// When the process started, from the kernel. Nil when unknown: such a process is never ended.
    public let startedAt: Date?

    public init(
        pid: Int32, parentPID: Int32, command: String, workingDirectory: String, clients: Int,
        startedAt: Date? = nil,
    ) {
        self.pid = pid
        self.parentPID = parentPID
        self.command = command
        self.workingDirectory = workingDirectory
        self.clients = clients
        self.startedAt = startedAt
    }
}

/// The background service the OpenCode CLI starts for a home outlives the command that needed it: it
/// is reparented to launchd, listens on the home's recorded port and answers no client once the tile
/// (or the one-shot read) is gone. Left alone, one Cockpit account home collected eight of them in a
/// day (3.11.2026). This sweep ends exactly those, at app start and every ten minutes: a TUI that
/// restarts on its own leaves its old service behind while the app runs (16.11.2026).
///
/// It never works by pattern: a process counts only when it is the `opencode serve --service` of this
/// user, reparented to launchd, running *in* one of the Cockpit's own `Accounts/<uuid>/OpenCodeHome`
/// folders, holding no client on its own listening port, and older than the minimum age. Every probe
/// has a deadline; on expiry nothing is ended. Foreign processes, other users' processes and services
/// inside a project folder stay untouched.
public enum OpenCodeOrphanedServices {
    /// Takes the sweep's deadline, so no probe can outlive it.
    public typealias Listing = @Sendable (Date) -> [OpenCodeServiceProcess]
    public typealias Termination = @Sendable (Int32) -> Bool

    /// The whole sweep, including all probes. The window start waits for it at most this long.
    public static let timeout: TimeInterval = 5
    /// Per probe (`ps`, one `lsof`).
    public static let probeTimeout: TimeInterval = 2
    /// A service younger than this may belong to a tile that is still connecting: never ended. The
    /// leftovers of an earlier run are minutes to hours old, so nothing real is missed.
    public static let minimumAge: TimeInterval = 30

    /// The processes the sweep may end: exactly the leftovers of the Cockpit's account homes.
    /// `before` is the sweep's start; `minimumAge` keeps a just-started service of a connecting tile.
    /// `protectedAccounts` (account UUIDs) are homes with a live tile: their services always stay.
    public static func orphans(
        _ listing: [OpenCodeServiceProcess], accountsRoot: URL, before: Date = Date(),
        minimumAge: TimeInterval = OpenCodeOrphanedServices.minimumAge, protectedAccounts: Set<String> = [],
    ) -> [OpenCodeServiceProcess] {
        let root = resolved(accountsRoot).path
        let cutoff = before.addingTimeInterval(-minimumAge)
        let protected = Set(protectedAccounts.map { $0.uppercased() })
        return listing.filter { process in
            guard process.parentPID == 1, process.clients == 0, isManagedServiceCommand(process.command),
                  let account = accountHome(of: process.workingDirectory, root: root) else { return false }
            return !protected.contains(account.uppercased())
                && (process.startedAt.map { $0 <= cutoff } ?? false)
        }
    }

    /// Ends the proven leftovers by their own PID and returns the stopped PIDs. SIGTERM only: the
    /// service owns OpenCode's session store and needs its orderly shutdown. A service that ignores it
    /// stays visible in the log instead of being killed hard; the next sweep tries again.
    /// A sweep that runs into its deadline ends nothing: a half-read process list proves nothing.
    @discardableResult
    public static func reap(
        listing: Listing = liveListing, terminate: Termination = terminate, accountsRoot: URL,
        timeout: TimeInterval = OpenCodeOrphanedServices.timeout,
        minimumAge: TimeInterval = OpenCodeOrphanedServices.minimumAge, protectedAccounts: Set<String> = [],
    ) -> [Int32] {
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(timeout)
        let found = orphans(
            listing(deadline), accountsRoot: accountsRoot, before: startedAt, minimumAge: minimumAge,
            protectedAccounts: protectedAccounts,
        )
        guard Date() < deadline else { return [] }
        var stopped: [Int32] = []
        for process in found where terminate(process.pid) {
            stopped.append(process.pid)
        }
        return stopped
    }

    /// `opencode serve --service`, by executable name and its trailing arguments.
    static func isManagedServiceCommand(_ command: String) -> Bool {
        let parts = command.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let executable = parts.first else { return false }
        return URL(fileURLWithPath: String(executable)).lastPathComponent == "opencode"
            && Array(parts.suffix(2)) == ["serve", "--service"]
    }

    /// The account UUID when `path` is exactly `<root>/<uuid>/OpenCodeHome`, else nil. Resolution keeps
    /// a symlinked or `/private`-prefixed path from slipping through or wrongly matching.
    static func accountHome(of path: String, root: String) -> String? {
        let home = resolved(URL(fileURLWithPath: path)).path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard home.hasPrefix(prefix) else { return nil }
        let parts = home.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1] == "OpenCodeHome", UUID(uuidString: String(parts[0])) != nil
        else { return nil }
        return String(parts[0])
    }

    private static func resolved(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    // MARK: - The real processes

    /// Every `opencode serve --service` of this user with its parent, folder, client count and start.
    public static func liveListing(deadline: Date) -> [OpenCodeServiceProcess] {
        managedServicePIDs(deadline: deadline).compactMap { pid, parentPID, command in
            guard let directory = SessionDirectoryReading.directory(of: pid),
                  SessionDirectoryReading.isOwnedByCurrentUser(pid) else { return nil }
            return OpenCodeServiceProcess(
                pid: pid, parentPID: parentPID, command: command, workingDirectory: directory,
                clients: clientCount(
                    forListing: run(
                        URL(fileURLWithPath: "/usr/sbin/lsof"),
                        ["-nP", "-a", "-p", String(pid), "-iTCP"], deadline: deadline,
                    ),
                ),
                startedAt: SessionDirectoryReading.startedAt(of: pid),
            )
        }
    }

    public static let terminate: Termination = { pid in
        kill(pid, SIGTERM) == 0
    }

    /// `ps` names pid, parent and command; the folder, the owner and the start time come from the
    /// kernel, so a renamed or relocated executable cannot fake them. Filtered to the fixed command
    /// first: one `lsof` per real service, not per process of the user.
    private static func managedServicePIDs(deadline: Date) -> [(Int32, Int32, String)] {
        guard let output = run(
            URL(fileURLWithPath: "/bin/ps"), ["-axo", "pid=,ppid=,command="], deadline: deadline,
        ) else { return [] }
        return output.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 3 else { return nil }
            guard let pid = Int32(parts[0]), let parentPID = Int32(parts[1]) else { return nil }
            let command = parts.dropFirst(2).joined(separator: " ")
            guard isManagedServiceCommand(command) else { return nil }
            return (pid, parentPID, command)
        }
    }

    /// Connections a client holds on the service's own loopback ports; `nil` output counts as one
    /// client, so a service is never ended on a doubt.
    static func clientCount(forListing listing: String?) -> Int {
        listing.map(clientConnections(in:)) ?? 1
    }

    /// Counts the ESTABLISHED sockets whose local endpoint is one of this process's own listening
    /// ports. The service also keeps *outbound* connections (telemetry, model catalog); they are no
    /// client and must not protect a leftover forever. `lsof -nP` prints them as
    /// `127.0.0.1:PORT->127.0.0.1:CLIENT` and marks the state last.
    static func clientConnections(in listing: String) -> Int {
        var listening: Set<String> = []
        var established: [String] = []
        for line in listing.split(whereSeparator: \.isNewline).dropFirst() {
            let tokens = line.split(separator: " ", omittingEmptySubsequences: true)
            guard let state = tokens.firstIndex(where: { $0.hasPrefix("(") }), state > 0 else { continue }
            let endpoint = tokens[state - 1]
            let local = endpoint.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let port = local.split(separator: ":").last.map(String.init) ?? ""
            guard !port.isEmpty else { continue }
            if line.hasSuffix("(LISTEN)") {
                listening.insert(port)
            } else if line.hasSuffix("(ESTABLISHED)") {
                established.append(port)
            }
        }
        return established.count { listening.contains($0) }
    }

    /// Runs one probe within the sweep's deadline through the shared bounded runner: `ps` and `lsof`
    /// print more than a pipe holds, so their output must be drained while they run. A probe that
    /// overruns its deadline, ends with an error or loses part of its output yields nil — the caller
    /// reads that as "client present", never as an empty result. The text is decoded lossily: a foreign
    /// process's non-UTF-8 arguments only blur its own line, while a service still qualifies only by its
    /// exact command, launchd parent and the kernel's working folder (never by this text alone).
    static func run(_ executable: URL, _ arguments: [String], deadline: Date) -> String? {
        guard let outcome = BoundedProcessRunner.run(
            executable, arguments, environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"],
            deadline: deadline, commandTimeout: probeTimeout,
        ), outcome.status == 0 else { return nil }
        return outcome.lossyText
    }
}

/// The kernel's own answer about a process: its working folder, its owner and its start.
enum SessionDirectoryReading {
    static func directory(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.hasPrefix("/") ? path : nil
    }

    static func isOwnedByCurrentUser(_ pid: Int32) -> Bool {
        bsdInfo(of: pid)?.pbi_uid == getuid()
    }

    static func startedAt(of pid: Int32) -> Date? {
        guard let info = bsdInfo(of: pid) else { return nil }
        let seconds = TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
        return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
    }

    private static func bsdInfo(of pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }
}
