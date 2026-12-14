import CoreDomain
import Foundation

/// The slot's files and process checks. Extracted so both declarations stay within the size limits.
extension HostBuildSlot {
    // MARK: - State

    func reportQueue(_ ticket: BuildSlotTicket) {
        let position = tickets().filter { $0 != ticket && $0 < ticket }.count + 1
        report("Build-Slot belegt: \(label) wartet an Position \(position).")
    }

    func tickets() -> [BuildSlotTicket] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap(BuildSlotTicket.parse)
    }

    /// A helper that ended without releasing (crash, kill) leaves its ticket; it is not a queue.
    func dropDeadTickets() {
        for ticket in tickets() where !pidAlive(ticket.processID) {
            removeTicket(ticket)
        }
    }

    func write(_ name: String) throws {
        let url = directory.appending(path: name)
        try Data(label.utf8).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func removeTicket(_ ticket: BuildSlotTicket) {
        try? FileManager.default.removeItem(at: directory.appending(path: ticket.fileName))
    }

    var holderURL: URL {
        directory.appending(path: "holder")
    }

    /// Atomic and exclusive create: the content is complete before the holder name exists, so a crash
    /// between create and write can no longer leave an empty holder that blocks the host forever
    /// (review 5, point 11). `link` fails when the name exists; exactly one helper wins.
    func tryCreateHolder() -> Bool {
        let temporary = directory.appending(path: "holder.new." + UUID().uuidString.prefix(8).lowercased())
        let content = "\(getpid())\n\(label)\n"
        do {
            try Data(content.utf8).write(to: temporary, options: .atomic)
        } catch {
            return false
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard Darwin.link(temporary.path, holderURL.path) == 0 else { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: holderURL.path)
        return true
    }

    /// Rewrites the holder for the same process, keeping the label and the recorded child group.
    func writeHolder(child: Int32?) {
        let content = "\(getpid())\n\(label)\n" + (child.map { "\($0)\n" } ?? "")
        try? Data(content.utf8).write(to: holderURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: holderURL.path)
    }

    func holderPID() -> Int32? {
        holderLines().first.flatMap(Int32.init)
    }

    func holderLabel() -> String? {
        holderLines().dropFirst().first
    }

    func holderChild() -> Int32? {
        holderLines().dropFirst(2).first.flatMap(Int32.init)
    }

    func holderText() -> String? {
        try? String(contentsOf: holderURL, encoding: .utf8)
    }

    func holderLines() -> [String] {
        guard let text = holderText() else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    func removeHolder() {
        try? FileManager.default.removeItem(at: holderURL)
    }

    /// A holder is alive while its helper **or** the job it started still runs. Only the helper's PID
    /// would mark a `kill -9`ed helper dead while its build group keeps building (review 5, point 10).
    func holderHasLiveProcess() -> Bool {
        if let holder = holderPID(), pidAlive(holder) {
            return true
        }
        if let child = holderChild(), processGroupAlive(child) {
            return true
        }
        return false
    }
}
