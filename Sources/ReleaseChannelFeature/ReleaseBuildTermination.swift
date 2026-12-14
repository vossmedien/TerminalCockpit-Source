import Darwin
import Foundation

/// Ends every process of one candidate's build: SIGTERM first, SIGKILL after a grace period.
/// A build is more than the process group `release-run` started: build scripts detach workers into
/// their own session (`remote-build-phase.py` starts its local runner with `start_new_session`), and
/// those leave the group and their parent. A process counts as part of the build when it started no
/// earlier than the build and belongs to the recorded leader's group, works inside the candidate
/// worktree, or descends from such a process. The leader is the recorded PID only with its recorded
/// start time, so an ended or reused PID never adds a foreign process. macOS hides another process's
/// environment, so the candidate variable cannot serve as the mark.
public enum ReleaseBuildTermination {
    public struct Outcome: Equatable, Sendable {
        /// Distinct build processes that received a signal.
        public var signaled: Int
        public var usedKill: Bool
        /// Build processes still alive after SIGKILL.
        public var remaining: Int
    }

    public static func stop(build: ReleaseBuildRecord?, worktreePath: String?, grace: TimeInterval = 10) -> Outcome {
        let target = Target(build: build, worktreePath: worktreePath)
        // Members stay known once seen: a worker's children lose their parent when the worker ends first.
        var known = Set<ProcessIdentity>()
        // nil: the process table could not be read (it always holds this process), so nothing is known.
        func signal(_ number: Int32) -> Int? {
            let rows = ProcessTable.current()
            guard !rows.isEmpty else { return nil }
            known.formUnion(target.members(rows, known: known))
            let alive = rows.map(\.identity).filter(known.contains)
            for member in alive {
                kill(member.pid, number)
            }
            return alive.count
        }
        guard signal(SIGTERM) != 0 else { return Outcome(signaled: 0, usedKill: false, remaining: 0) }
        let deadline = Date().addingTimeInterval(grace)
        while Date() < deadline {
            usleep(250_000)
            // Late children of the build also get SIGTERM; an empty build has ended.
            if signal(SIGTERM) == 0 {
                return Outcome(signaled: known.count, usedKill: false, remaining: 0)
            }
        }
        _ = signal(SIGKILL)
        usleep(300_000)
        let remaining = ProcessTable.current().map(\.identity).filter(known.contains).count
        return Outcome(signaled: known.count, usedKill: true, remaining: remaining)
    }

    /// The history line for a stop.
    public static func summary(_ outcome: Outcome, label: String, grace: TimeInterval = 10) -> String {
        guard outcome.signaled > 0 else { return "\(label): kein laufender Build-Prozess" }
        let how = outcome.usedKill ? "TERM, KILL nach \(Int(grace)) s" : "TERM"
        let rest = outcome.remaining > 0 ? ", \(outcome.remaining) noch aktiv" : ""
        return "\(label): \(outcome.signaled) Build-Prozesse beendet (\(how))\(rest)"
    }

    struct ProcessIdentity: Hashable {
        let pid: pid_t
        let start: TimeInterval
    }

    struct ProcessRow {
        let identity: ProcessIdentity
        let parent: pid_t
        let group: pid_t
    }

    struct Target {
        let leader: pid_t?
        let leaderStart: TimeInterval?
        let earliest: TimeInterval
        let worktree: String?

        init(build: ReleaseBuildRecord?, worktreePath: String?) {
            leader = build?.processID
            leaderStart = build?.processStart
            // ISO-8601 storage drops fractions of a second; one second of slack keeps the leader inside.
            earliest = build.map { $0.startedAt.timeIntervalSince1970 - 1 } ?? .infinity
            // The kernel reports real paths (`/private/var/…`); Foundation's resolution drops `/private`.
            worktree = worktreePath.flatMap { path in
                realpath(path, nil).map { resolved in
                    defer { free(resolved) }
                    return String(cString: resolved)
                }
            }
        }

        /// `known` members seed the descent, so their later children count after the worktree is gone.
        func members(_ rows: [ProcessRow], known: Set<ProcessIdentity> = []) -> Set<ProcessIdentity> {
            let own = ancestors(of: getpid(), rows)
            let candidates = rows.filter { $0.identity.start >= earliest && !own.contains($0.identity.pid) }
            let group = groupIsBuild(rows) ? leader : nil
            var members = Set(candidates.filter { $0.group == group || worksInWorktree($0.identity.pid) }
                .map(\.identity.pid))
            members.formUnion(candidates.map(\.identity).filter(known.contains).map(\.pid))
            var grew = true
            while grew {
                grew = false
                for row in candidates where !members.contains(row.identity.pid) && members.contains(row.parent) {
                    members.insert(row.identity.pid)
                    grew = true
                }
            }
            return Set(candidates.map(\.identity).filter { members.contains($0.pid) })
        }

        /// The group of the recorded leader is this build's while the live leader still has the recorded
        /// start time. With the leader gone, the kernel issues its PID to nobody while the group has members.
        private func groupIsBuild(_ rows: [ProcessRow]) -> Bool {
            guard let leader, leader > 1 else { return false }
            guard let row = rows.first(where: { $0.identity.pid == leader }) else { return true }
            guard row.group == leader, row.identity.start >= earliest else { return false }
            return leaderStart.map { abs($0 - row.identity.start) < 0.001 } ?? true
        }

        private func worksInWorktree(_ pid: pid_t) -> Bool {
            guard let worktree, let directory = ProcessTable.workingDirectory(of: pid) else { return false }
            return directory == worktree || directory.hasPrefix(worktree + "/")
        }

        /// This process and its ancestors: whoever rejects is never part of the build it stops.
        private func ancestors(of pid: pid_t, _ rows: [ProcessRow]) -> Set<pid_t> {
            let parents = Dictionary(rows.map { ($0.identity.pid, $0.parent) }) { first, _ in first }
            var chain: Set<pid_t> = [pid]
            var current = pid
            while let parent = parents[current], parent > 1, chain.insert(parent).inserted {
                current = parent
            }
            return chain
        }
    }
}

/// This user's live processes from the kernel's process table; zombies are already gone for a stop.
enum ProcessTable {
    static func current() -> [ReleaseBuildTermination.ProcessRow] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        // The table may grow between the size query and the read.
        var table = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
        size = table.count * stride
        guard sysctl(&mib, 4, &table, &size, nil, 0) == 0 else { return [] }
        return table.prefix(size / stride).compactMap { info in
            let proc = info.kp_proc
            guard proc.p_pid > 1, proc.p_stat != SZOMB else { return nil }
            let start = proc.p_un.__p_starttime
            return .init(
                identity: .init(pid: proc.p_pid, start: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000),
                parent: info.kp_eproc.e_ppid, group: info.kp_eproc.e_pgid,
            )
        }
    }

    static func startTime(of pid: pid_t) -> TimeInterval? {
        current().first { $0.identity.pid == pid }?.identity.start
    }

    /// The working directory of one of this user's processes; nil when the kernel refuses it.
    static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { bytes in
            String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
        }
    }
}
