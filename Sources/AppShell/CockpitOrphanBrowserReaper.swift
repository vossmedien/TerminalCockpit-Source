import CoreDomain
import Darwin
import Foundation
import os
import TerminalAPI

/// Native parent link and birth identity of one process owned by this user. No command lines.
struct CockpitBrowserProcessRow: Equatable, Sendable {
    let identity: TerminalProcessIdentity
    let parentPID: Int32
    /// Process group; nil when unread. A child in its root's group is a stdio child, not a daemon.
    var group: Int32?
}

/// Browsers started below a bound session root, typically by a per-session stdio MCP server. Roots are the
/// retained terminal identities ADR 0032 binds; the read-only sampler itself still never signals.
/// A claim is only recorded while the retained root identity is alive, so a browser that starts and loses
/// its root between two passes, or one from before an app restart, stays unclaimed. It is reaped once the
/// root has provably ended (ESRCH or another birth) and the process that launched the browser is gone too,
/// e.g. after sleeping or closing the session. Unclaimed processes are never signalled; every signal
/// re-validates the browser's birth identity first.
struct CockpitBrowserClaims: Equatable, Sendable {
    struct Claim: Equatable, Sendable {
        let browser: TerminalProcessIdentity
        let root: TerminalProcessIdentity
        /// The launching process; while it lives (e.g. a detached service), the browser stays its own.
        let parent: TerminalProcessIdentity
        let sessionID: SessionID
        var terminationRequestedAt: Date?
        var killed = false
        /// A direct stdio child of the root (an MCP server), not a browser.
        var isHelper = false
    }

    static let terminationGrace: TimeInterval = 10

    private(set) var claims: [Int32: Claim] = [:]

    /// Walks only below validated roots and stops at the first browser, so its helpers stay its own.
    /// A direct child in the root's process group (a stdio MCP server, not a shell) is claimed as well:
    /// once the root ended it is an orphan of this session. A daemon left the group and stays its own.
    mutating func record(
        rows: [Int32: CockpitBrowserProcessRow], roots: [SessionID: TerminalProcessIdentity],
        executablePath: (Int32) -> String?,
    ) {
        let children = rows.values.reduce(into: [Int32: [Int32]]()) {
            $0[$1.parentPID, default: []].append($1.identity.processIdentifier)
        }
        for (sessionID, root) in roots {
            guard let rootRow = rows[root.processIdentifier], rootRow.identity == root else { continue }
            var frontier = children[root.processIdentifier, default: []]
            while let pid = frontier.popLast() {
                guard let row = rows[pid], let parent = rows[row.parentPID] else { continue }
                if let claim = claims[pid] {
                    if claim.isHelper {
                        frontier += children[pid, default: []]
                    }
                    continue
                }
                let path = executablePath(pid)
                let browser = path.map(Self.isBrowserExecutable) == true
                let helper = !browser && row.parentPID == root.processIdentifier && row.group != nil
                    && row.group == rootRow.group && path.map(Self.isHelperExecutable) == true
                if browser || helper {
                    claims[pid] = .init(
                        browser: row.identity, root: root, parent: parent.identity, sessionID: sessionID,
                        isHelper: helper,
                    )
                }
                if !browser {
                    frontier += children[pid, default: []]
                }
            }
        }
    }

    /// Never a CLI's own service (an OpenCode or Codex server is retained or swept by its own owner) and
    /// never a tool shell: a command such as `git commit` may still be finishing its own work.
    static func isHelperExecutable(_ path: String) -> Bool {
        !["opencode", "codex", "zsh", "bash", "sh", "dash", "fish", "sandbox-exec"]
            .contains(URL(fileURLWithPath: path).lastPathComponent)
    }

    /// SIGTERM once root and launcher have ended, SIGKILL after the grace period; a helper only ever gets
    /// SIGTERM, so a server can shut down in order. Gone or reused PIDs drop out.
    /// `ended` must only confirm a definite exit; an unreadable process counts as alive.
    mutating func reap(
        rows: [Int32: CockpitBrowserProcessRow], now: Date, ended: (TerminalProcessIdentity) -> Bool,
        signal: (TerminalProcessIdentity, Int32) -> Bool,
    ) -> [Claim] {
        var signalled: [Claim] = []
        for (pid, claim) in claims {
            guard let row = rows[pid], row.identity == claim.browser else {
                claims[pid] = nil
                continue
            }
            guard !claim.killed, row.parentPID == 1 || ended(claim.parent), ended(claim.root) else { continue }
            if let requested = claim.terminationRequestedAt {
                guard !claim.isHelper, now.timeIntervalSince(requested) >= Self.terminationGrace,
                      signal(claim.browser, SIGKILL) else { continue }
                claims[pid]?.killed = true
            } else {
                guard signal(claim.browser, SIGTERM) else { continue }
                claims[pid]?.terminationRequestedAt = now
            }
            signalled.append(claims[pid] ?? claim)
        }
        return signalled
    }

    /// Main executables only; helper processes live under a different path and end with their browser.
    static func isBrowserExecutable(_ path: String) -> Bool {
        let name = URL(fileURLWithPath: path).lastPathComponent
        if name == "chrome-headless-shell" {
            return true
        }
        let bundled = [
            "Google Chrome",
            "Google Chrome Beta",
            "Google Chrome Dev",
            "Google Chrome Canary",
            "Google Chrome for Testing",
            "Chromium",
        ]
        return bundled.contains(name) && path.hasSuffix(".app/Contents/MacOS/" + name)
    }
}

/// Read-only native enumeration of this user's processes, plus the identity-checked signal.
enum CockpitBrowserProcessSnapshot {
    /// Nil when the native list may be truncated; a partial snapshot never feeds a reaping decision.
    static func capture() -> [Int32: CockpitBrowserProcessRow]? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var identifiers = [Int32](repeating: 0, count: Int(count) + 64)
        let captured = identifiers.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard captured > 0, captured < identifiers.count else { return nil }
        var rows: [Int32: CockpitBrowserProcessRow] = [:]
        for pid in identifiers.prefix(Int(captured)) where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_pid == UInt32(pid),
                  info.pbi_uid == getuid(), info.pbi_start_tvsec > 0, info.pbi_start_tvusec < 1_000_000,
                  info.pbi_status != UInt32(SZOMB) else { continue }
            rows[pid] = .init(
                identity: .init(
                    processIdentifier: pid,
                    seconds: info.pbi_start_tvsec,
                    microseconds: info.pbi_start_tvusec,
                ),
                parentPID: Int32(bitPattern: info.pbi_ppid),
                group: Int32(bitPattern: info.pbi_pgid),
            )
        }
        return rows
    }

    static func executablePath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(bytes: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    /// Reap on the snapshot first, then record new claims from it; a partial snapshot changes nothing.
    static func pass(
        _ claims: inout CockpitBrowserClaims, roots: [SessionID: TerminalProcessIdentity],
    ) -> [CockpitBrowserClaims.Claim] {
        guard let rows = capture() else { return [] }
        let signalled = claims.reap(rows: rows, now: Date(), ended: ended, signal: signal)
        claims.record(rows: rows, roots: roots, executablePath: executablePath)
        return signalled
    }

    /// Only ESRCH, another birth or a zombie prove an exit, as in NativeProcessDescendantTermination.isGone.
    static func ended(_ identity: TerminalProcessIdentity) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        errno = 0
        guard proc_pidinfo(identity.processIdentifier, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return errno == ESRCH
        }
        return info.pbi_start_tvsec != identity.seconds || info.pbi_start_tvusec != identity.microseconds
            || info.pbi_status == UInt32(SZOMB)
    }

    /// The PID is signalled only while it still carries the claimed birth identity.
    static func signal(_ identity: TerminalProcessIdentity, _ signal: Int32) -> Bool {
        TerminalProcessIdentity.capture(identity.processIdentifier) == identity
            && kill(identity.processIdentifier, signal) == 0
    }
}

@MainActor
final class CockpitOrphanBrowserReaper {
    static let shared = CockpitOrphanBrowserReaper()
    private static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "browser-reaper")

    private var claims = CockpitBrowserClaims()
    private var isRunning = false

    func pass(roots: [SessionID: TerminalProcessIdentity]) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        let (updated, signalled) = await Task.detached(priority: .utility) { [claims] in
            var claims = claims
            let signalled = CockpitBrowserProcessSnapshot.pass(&claims, roots: roots)
            return (claims, signalled)
        }.value
        claims = updated
        for claim in signalled {
            Self.logger.notice("""
            orphan \(claim.isHelper ? "helper" : "browser", privacy: .public) \
            \(claim.browser.processIdentifier, privacy: .public) of ended session \
            \(claim.sessionID.rawValue.uuidString, privacy: .private): \(
                claim.killed ? "SIGKILL" : "SIGTERM",
                privacy: .public,
            )
            """)
        }
    }
}

extension CockpitRootView {
    /// Runs in the existing maintenance cycle. Only retained, validated session roots can bind a browser.
    func reapOrphanBrowsers() async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
        let roots = Dictionary(workspaceSessions.compactMap { session in
            runtimeStore.runtime(for: session.id)?.lifecycle.existingProcessIdentity.map { (session.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        await CockpitOrphanBrowserReaper.shared.pass(roots: roots)
    }
}
