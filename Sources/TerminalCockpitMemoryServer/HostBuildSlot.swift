import CoreDomain
import Darwin
import Foundation

/// The host's one build/test/deploy slot, shared by every Cockpit helper (K1, SPAR-AC-6). A second
/// job waits in arrival order and starts by itself; nothing is refused. A crashed holder or waiter
/// is dropped by its process check, so no stale lock survives a restart. The state is two kinds of
/// small files, no daemon and no database.
struct HostBuildSlot {
    let directory: URL
    let label: String
    var now: () -> Date = Date.init
    var pidAlive: (Int32) -> Bool = HostBuildSlot.processAlive
    var processGroupAlive: (Int32) -> Bool = HostBuildSlot.processGroupAlive
    var report: (String) -> Void = { line in
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    var pollInterval: TimeInterval = 1
    /// A holder this old is reported: a build that hangs keeps the host slot, and the contract says
    /// nobody kills a foreign build automatically (review 5, point 12).
    var staleHolderAfter: TimeInterval = 2 * 60 * 60
    /// An empty holder can only come from a crash between create and write in an older build; it is
    /// dropped after this grace instead of blocking the host forever (review 5, point 11).
    var emptyHolderGrace: TimeInterval = 5
    /// A wait that never ends is a defect, not a queue: the hard limit ends `acquire` with an error
    /// (review 8, orchestrator finding 2.11.2026). It uses a monotonic clock, so a test's frozen
    /// `now` cannot switch it off. The release path's own lease cap sits below this value.
    var maximumWait: TimeInterval = 30 * 60
    /// Warn once per holder, not on every poll step.
    private nonisolated(unsafe) static var warnedHolder: String?

    /// The one real host slot. Production names it only here; a test gets its own directory and wait
    /// through `ReleaseRunCommand.run`'s parameters, never through the environment (review 10,
    /// blocker 1).
    static var standardDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appending(path: "Terminal Cockpit/BuildSlot", directoryHint: .isDirectory)
    }

    static func standard(label: String) -> HostBuildSlot {
        .init(directory: standardDirectory, label: label)
    }

    /// Waits until this job holds the slot; prints its place so a long queue is visible. `onWait` runs
    /// once per wait step, so a long queue can keep its own lease alive instead of letting it expire
    /// while it waits (SPAR-AC-9, release-run). It may throw: a caller that must not wait forever ends
    /// its own wait here and gives up instead of renewing its lease without limit (review 7, W3).
    func acquire(onWait: () throws -> Void = {}) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        let ticket = BuildSlotTicket(
            millis: Int64(now().timeIntervalSince1970 * 1000), processID: getpid(),
            token: String(UUID().uuidString.prefix(8)).lowercased(),
        )
        try write(ticket.fileName)
        let started = DispatchTime.now().uptimeNanoseconds
        while true {
            if elapsed(since: started) >= maximumWait {
                removeTicket(ticket)
                throw HostBuildSlotError.waitTimeout(label: label, waited: maximumWait)
            }
            try onWait()
            dropDeadTickets()
            if holderHasLiveProcess() {
                reportStaleHolder()
                reportAndSleep(ticket)
                continue
            }
            // Only the holder that was just read as dead is dropped; a fresh one written in between
            // stays, so no waiter deletes a holder it did not see (K1).
            removeStaleHolder(observed: holderText())
            guard BuildSlotOrder.next(tickets(), alive: pidAlive) == ticket else {
                reportAndSleep(ticket)
                continue
            }
            if tryCreateHolder() {
                // A job that arrived earlier but wrote its ticket just now keeps its place; a later
                // waiter never takes the slot from a job that already holds it.
                if let older = BuildSlotOrder.olderThan(ticket, in: tickets(), alive: pidAlive) {
                    removeHolder()
                    reportAndSleep(older)
                    continue
                }
                removeTicket(ticket)
                report("Build-Slot: \(label) läuft.")
                return
            }
            reportAndSleep(ticket)
        }
    }

    private func elapsed(since start: UInt64) -> TimeInterval {
        TimeInterval(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000_000
    }

    private func reportAndSleep(_ ticket: BuildSlotTicket) {
        reportQueue(ticket)
        Thread.sleep(forTimeInterval: pollInterval)
    }

    /// Releases the slot only when this process and label hold it; another holder stays untouched.
    func release() {
        guard let holder = holderPID(), holder == getpid(), holderLabel() == label else { return }
        removeHolder()
        Self.warnedHolder = nil
        report("Build-Slot: \(label) frei.")
    }

    /// Records the process group of the job this helper started. The group outlives a killed helper
    /// (`kill -9` of `release-run`), so the slot stays taken until the build really ends instead of
    /// letting a second build run in parallel (review 5, point 10).
    func recordChild(_ processGroup: Int32) {
        guard let holder = holderPID(), holder == getpid(), holderLabel() == label else { return }
        writeHolder(child: processGroup)
    }

    /// The started job ended: the group no longer keeps the slot.
    func clearChild() {
        guard let holder = holderPID(), holder == getpid(), holderLabel() == label else { return }
        writeHolder(child: nil)
    }

    /// The current holder for status reads. A hanging holder is visible here, not only on a waiter's
    /// stderr, so the release status and the user can see why the host slot is blocked (review 6,
    /// point 9). Read-only: it never changes the slot.
    func status() -> [String: Any] {
        guard holderHasLiveProcess() || holderPID() != nil else {
            return ["held": false]
        }
        var value: [String: Any] = [
            "held": true,
            "label": holderLabel() ?? "",
            "pid": Int(holderPID() ?? 0),
            "child": Int(holderChild() ?? 0),
            "waiting": tickets().count,
        ]
        if let attributes = try? FileManager.default.attributesOfItem(atPath: holderURL.path),
           let started = attributes[.modificationDate] as? Date {
            value["since"] = started.ISO8601Format()
            value["stale"] = now().timeIntervalSince(started) >= staleHolderAfter
        }
        return value
    }

    /// Reports a holder that keeps the slot for a long time. The contract names the rule: nobody kills a
    /// foreign build automatically, the user decides (review 5, point 12).
    private func reportStaleHolder() {
        guard let holder = holderPID() else { return }
        let identity = "\(holder)/\(holderLabel() ?? "-")"
        guard Self.warnedHolder != identity,
              let attributes = try? FileManager.default.attributesOfItem(atPath: holderURL.path),
              let started = attributes[.modificationDate] as? Date,
              now().timeIntervalSince(started) >= staleHolderAfter else { return }
        Self.warnedHolder = identity
        report("Build-Slot: Halter \(identity) belegt den Slot seit mehr als "
            + "\(Int(staleHolderAfter / 60)) min. Ein hängender Bau wird nicht automatisch beendet; "
            + "der Nutzer entscheidet, ob er ihn beendet.")
    }

    /// Drops the holder only when its content is still exactly what was read as dead. The rename is
    /// atomic, so a holder written in between is put back instead of being deleted by a waiter. An
    /// empty holder (an older build crashed between create and write) is dropped after the grace.
    private func removeStaleHolder(observed: String?) {
        guard let observed else { return }
        if observed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard holderIsOlderThan(emptyHolderGrace) else { return }
        }
        let parked = directory.appending(path: "holder.stale." + UUID().uuidString.prefix(8).lowercased())
        guard (try? FileManager.default.moveItem(at: holderURL, to: parked)) != nil else { return }
        defer { try? FileManager.default.removeItem(at: parked) }
        let parkedText = (try? String(contentsOf: parked, encoding: .utf8)) ?? ""
        guard parkedText == observed else {
            // A fresh holder appeared between the read and the rename: it keeps the slot.
            try? FileManager.default.moveItem(at: parked, to: holderURL)
            return
        }
    }

    private func holderIsOlderThan(_ interval: TimeInterval) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: holderURL.path),
              let started = attributes[.modificationDate] as? Date else { return false }
        return now().timeIntervalSince(started) >= interval
    }

    static func processAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    /// Whether a process group still has members. A dead leader's children keep the group.
    static func processGroupAlive(_ processGroup: Int32) -> Bool {
        guard processGroup > 1 else { return false }
        if killpg(processGroup, 0) == 0 {
            return true
        }
        return errno == EPERM
    }
}

enum HostBuildSlotError: LocalizedError, Equatable {
    /// The wait exceeded its hard limit; nothing was acquired.
    case waitTimeout(label: String, waited: TimeInterval)

    var errorDescription: String? {
        switch self {
        case let .waitTimeout(label, waited):
            "Der Build-Slot für \(label) war nach \(String(format: "%.1f", waited)) Sekunden nicht frei. "
                + "Nichts gestartet; der belegende Bau bleibt sichtbar."
        }
    }
}
