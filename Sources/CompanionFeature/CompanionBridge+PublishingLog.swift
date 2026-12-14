import CompanionAPI
import OSLog

extension CompanionBridge {
    private static let publishLog = Logger(
        subsystem: "de.exampleorg.TerminalCockpit", category: "companion-publish",
    )

    /// Stable record names contain only a hash or an ID, never text or the encrypted payload.
    func logAlertPublish(_ items: [CompanionEnvelope], event: String) {
        let names = items.filter { $0.kind.zone == .alerts }.map(\.recordName).sorted()
        guard !names.isEmpty else { return }
        let summary = "\(event): \(names.count) records \(names.joined(separator: ","))"
        Self.publishLog.notice("alert publish \(summary, privacy: .public)")
    }

    /// Records removed from the iPhone's mirror because they left the Mac's state.
    func logRemoval(_ names: [String], kind: CompanionItemKind) {
        guard !names.isEmpty else { return }
        let summary = "\(names.count) \(kind.rawValue) records \(names.sorted().joined(separator: ","))"
        Self.publishLog.notice("mirror removed \(summary, privacy: .public)")
    }

    /// What iCloud holds after the sweep's whole-zone read, against this tick's mirror: counts and record
    /// names only (the stored payloads are sealed), so the iPhone's view can be checked without it.
    func logInventory(_ items: [CompanionEnvelope], current: Set<String>, read: TimeInterval) {
        let kinds = Dictionary(grouping: items, by: \.kind)
            .map { "\($0.key.rawValue)=\($0.value.count)" }.sorted().joined(separator: " ")
        let stored = Set(items.map(\.recordName))
        let missing = current.filter { !stored.contains($0) && !$0.hasPrefix("heartbeat.") }
        let chat = current.filter { $0.hasPrefix("chat.") }.count
        let sample = missing.sorted().prefix(8).joined(separator: ",")
        let line = "mirror inventory: \(kinds); current \(current.count) (chat \(chat)), "
            + "not in iCloud \(missing.count) \(sample); read \(Int(read)) s"
        Self.publishLog.notice("\(line, privacy: .public)")
    }

    /// From the iPhone's send to the Mac's read and to the end of the work. IDs and times only.
    func logCommandTiming(_ command: CompanionCommand, readAt: Date, now: Date = Date()) {
        let read = readAt.timeIntervalSince(command.createdAt), done = now.timeIntervalSince(command.createdAt)
        let line = "command \(command.action.rawValue) \(command.commandID.uuidString) "
            + "read +\(String(format: "%.1f", read)) s, done +\(String(format: "%.1f", done)) s"
        Self.publishLog.notice("\(line, privacy: .public)")
    }

    private static var lastSyncLog = Date.distantPast
    private static var lastTrackLog = Date.distantPast

    /// One line a minute: records waiting per track and how many this minute's passes took.
    func noteTracks(
        _ due: [CompanionMirrorPacing.Track: [CompanionEnvelope]], leases: Int, selected: Int, now: Date,
    ) {
        trackCounts["selected", default: 0] += selected
        agedBacklog = due[.aged]?.count ?? 0
        guard now.timeIntervalSince(Self.lastTrackLog) >= 60 else { return }
        Self.lastTrackLog = now
        let line = "mirror tracks: prompt \(due[.prompt]?.count ?? 0), status \(due[.status]?.count ?? 0), "
            + "aged \(due[.aged]?.count ?? 0) (leases \(leases)), selected this minute \(trackCounts["selected"] ?? 0)"
        trackCounts = [:]
        Self.publishLog.notice("\(line, privacy: .public)")
    }

    /// Code, underlying code, retry-after and phase, which the plain error text leaves out.
    func logFailure(_ error: Error, phase: String) {
        let error = error as NSError
        let underlying = (error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
        let line = "mirror failure \(phase): \(error.domain) \(error.code), underlying "
            + "\(underlying.map(String.init) ?? "-"), retry-after "
            + "\(Self.retryAfter(of: error).map { String($0) } ?? "-")"
        Self.publishLog.error("\(line, privacy: .public)")
    }

    func logUploadBatch(_ count: Int, event: String) {
        Self.publishLog.notice("mirror batch \(event, privacy: .public): \(count) envelopes")
    }

    /// Every change, and otherwise one line a minute: a stalled mirror shows as missing lines.
    func logSync(questions: Int, changed: Int, vanished: Int, now: Date = Date()) {
        guard changed > 0 || vanished > 0 || now.timeIntervalSince(Self.lastSyncLog) >= 60 else { return }
        Self.lastSyncLog = now
        Self.publishLog.notice(
            "mirror sync: \(questions) questions, \(changed) saved, \(vanished) removed",
        )
    }
}
