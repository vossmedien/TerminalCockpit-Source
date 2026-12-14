import Darwin
import Foundation

enum NativeProcessDescendantInventory {
    struct Process: Equatable, Sendable {
        let identity: CodexManagedProcessIdentity
        let parentIdentifier: Int32
        let groupIdentifier: Int32

        static func capture(_ pid: Int32) -> Self? {
            guard pid > 0, let identity = CodexManagedProcessIdentity.capture(pid) else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_pid == UInt32(pid), info.pbi_start_tvsec == identity.seconds,
                  info.pbi_start_tvusec == identity.microseconds,
                  let parent = Int32(exactly: info.pbi_ppid), let group = Int32(exactly: info.pbi_pgid),
                  CodexManagedProcessIdentity.capture(pid) == identity else { return nil }
            return .init(identity: identity, parentIdentifier: parent, groupIdentifier: group)
        }
    }

    struct Descendant: Equatable, Sendable {
        let process: Process
        /// Root first, immediate parent last: every link was observed before parent termination.
        let ancestry: [CodexManagedProcessIdentity]

        func isCurrent(read: (Int32) -> Process?) -> Bool {
            guard !ancestry.isEmpty else { return false }
            var previous: Int32?
            for ancestor in ancestry {
                guard let current = read(ancestor.pid), current.identity == ancestor,
                      previous == nil || current.parentIdentifier == previous else { return false }
                previous = ancestor.pid
            }
            return read(process.identity.pid) == process && process.parentIdentifier == previous
        }

        /// Only after an identity-bound TERM was issued. A dead owned parent may reparent to
        /// launchd, but reuse/exec/group changes and arbitrary adoption never acquire authority.
        /// A parent still mid-exit is unreadable while its children have not been handed to launchd
        /// yet; its PID cannot be reused while a child still names it (candidate 1904 left a bound child
        /// running in that window). A readable parent must still be the original.
        func isCurrentAfterTerm(
            read: (Int32) -> Process?, isGone: (CodexManagedProcessIdentity) -> Bool,
        ) -> Bool {
            guard !ancestry.isEmpty, let current = read(process.identity.pid),
                  current.identity == process.identity,
                  current.groupIdentifier == process.groupIdentifier else { return false }
            let chain = ancestry + [process.identity]
            for index in 1 ..< chain.count {
                let parent = chain[index - 1]
                let child = chain[index]
                if isGone(child) {
                    continue
                }
                guard let observed = read(child.pid), observed.identity == child else { return false }
                if observed.parentIdentifier == parent.pid {
                    let current = read(parent.pid)
                    guard current?.identity == parent || current == nil && isGone(parent) else { return false }
                } else {
                    guard observed.parentIdentifier == 1, isGone(parent) else { return false }
                }
            }
            return true
        }
    }

    struct Snapshot: Sendable {
        let root: CodexManagedProcessIdentity
        let descendants: [Descendant]
        let isComplete: Bool
    }

    enum InventoryError: Error {
        case incompleteRead
    }

    static func capture(root: CodexManagedProcessIdentity) -> Snapshot {
        discover(root: root, children: childIdentifiers, read: Process.capture)
    }

    /// A zombie child hides whatever it left with launchd, so it stays an unknown descendant.
    /// A CLI reaps a child that ended on TERM shortly after; this waits a bounded time for that.
    static func waitUntilReaped(_ parent: Int32, attempts: Int) async {
        for _ in 0 ..< attempts {
            guard let children = try? childIdentifiers(parent),
                  children.contains(where: HostExitSettling.hasExited) else { return }
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch { return }
        }
    }

    /// Injected readers keep ancestry/reuse/limit regressions independent of real customer jobs.
    static func discover(
        root: CodexManagedProcessIdentity, maximumProcesses: Int = 4096, maximumDepth: Int = 64,
        children: (Int32) throws -> [Int32], read: (Int32) -> Process?,
    ) -> Snapshot {
        var descendants: [Descendant] = []
        var pending: [(CodexManagedProcessIdentity, [CodexManagedProcessIdentity])] = [(root, [root])]
        var seen: Set<Int32> = [root.pid]
        guard maximumProcesses > 0, maximumDepth > 0, read(root.pid)?.identity == root else {
            return .init(root: root, descendants: [], isComplete: false)
        }
        var complete = true
        var index = 0
        while index < pending.count {
            let (parent, ancestry) = pending[index]
            index += 1
            guard read(parent.pid)?.identity == parent else { complete = false; continue }
            do {
                for pid in try children(parent.pid) {
                    if seen.contains(pid) {
                        continue
                    }
                    guard seen.count < maximumProcesses, ancestry.count <= maximumDepth else {
                        complete = false
                        break
                    }
                    seen.insert(pid)
                    guard let process = read(pid), process.parentIdentifier == parent.pid else {
                        complete = false
                        continue
                    }
                    let child = Descendant(process: process, ancestry: ancestry)
                    guard child.isCurrent(read: read) else { complete = false; continue }
                    descendants.append(child)
                    pending.append((process.identity, ancestry + [process.identity]))
                }
            } catch { complete = false }
        }
        if read(root.pid)?.identity != root {
            complete = false
        }
        return .init(root: root, descendants: descendants, isComplete: complete)
    }

    static func childIdentifiers(_ parent: Int32) throws -> [Int32] {
        errno = 0
        let count = proc_listchildpids(parent, nil, 0)
        guard count >= 0, count < 4096, count != 0 || errno == 0 else { throw InventoryError.incompleteRead }
        var pids = [Int32](repeating: 0, count: Int(count) + 32)
        errno = 0
        let captured = pids.withUnsafeMutableBytes {
            proc_listchildpids(parent, $0.baseAddress, Int32($0.count))
        }
        guard captured >= 0, captured < pids.count, captured != 0 || errno == 0 else {
            throw InventoryError.incompleteRead
        }
        return Array(pids.prefix(Int(captured))).filter { $0 > 0 }
    }
}
