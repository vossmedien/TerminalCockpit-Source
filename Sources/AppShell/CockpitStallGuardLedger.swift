import AutomationDomain
import Foundation

/// The watchdog's memory and log in `stall-guard.json`: when it last swept, which stall episodes it already
/// acted on (no second push across restarts), which inbox entries it keeps open, and one line per action.
/// A missing or unreadable file starts empty; then an episode may be acted on once more, never in a loop.
struct CockpitStallGuardLedger: Codable, Equatable, Sendable {
    struct Line: Codable, Equatable, Sendable {
        var at: Date
        var kind: String
        var subject: String
        var label: String
        var action: String
        var outcome: String
    }

    nonisolated static let keptActions: TimeInterval = 7 * 24 * 60 * 60
    nonisolated static let keptLines = 300

    var lastSweep: Date?
    var acted: [String: Date] = [:]
    var openEvents: [String] = []
    var log: [Line] = []
    /// When each observed tile without transcript last changed (session ID → date), so a restart neither
    /// resolves an open stall nor starts a new episode for it.
    var activity: [String: Date]?

    nonisolated static var standardFile: URL {
        OpenCodeSessionSupport.applicationSupport.appending(path: "stall-guard.json")
    }

    nonisolated static func load(from file: URL = standardFile) -> Self {
        guard let data = try? Data(contentsOf: file) else { return Self() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Self.self, from: data)) ?? Self()
    }

    nonisolated func save(to file: URL = standardFile) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// Records one line, logs it, and drops what is older than the ledger keeps.
    mutating func record(_ finding: CockpitStallGuard.Finding, action: String, outcome: String, now: Date) {
        log.append(.init(
            at: now, kind: finding.kind.rawValue, subject: finding.subject, label: finding.label,
            action: action, outcome: outcome,
        ))
        if log.count > Self.keptLines {
            log.removeFirst(log.count - Self.keptLines)
        }
        let line = "stall-guard \(finding.kind.rawValue) \(finding.subject): \(action) → \(outcome)"
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
    }

    mutating func noteActed(_ key: String, now: Date) {
        acted[key] = now
        acted = acted.filter { now.timeIntervalSince($0.value) < Self.keptActions }
    }
}

extension CockpitStallGuard {
    /// The inbox entry of a stall nothing here can solve: what stands still, why, and what to do.
    static func event(_ finding: Finding, now: Date) -> InboxEvent {
        InboxEvent(
            id: finding.eventID, kind: .recovery, status: .waiting,
            title: String(localized: "Steht still: \(finding.label)", bundle: .main),
            body: [
                String(localized: "Grund: \(finding.reason)", bundle: .main),
                String(localized: "Aktion: \(finding.action)", bundle: .main),
            ].joined(separator: "\n"),
            source: .init(label: finding.label, projectID: finding.projectID, sessionID: finding.sessionID),
            createdAt: now,
        )
    }

    /// An earlier entry whose subject moves again or is gone.
    static func resolvedEvent(id: String, now: Date, toLead: Bool = false) -> InboxEvent {
        InboxEvent(
            id: id, kind: .recovery, status: .resolved,
            title: toLead
                ? String(localized: "An den Projektlead übergeben", bundle: .main)
                : String(localized: "Läuft wieder oder ist erledigt", bundle: .main),
            body: toLead
                ? String(localized: "Der Wächter hat den Stillstand dem Projektlead gemeldet.", bundle: .main)
                : String(localized: "Der Wächter findet hier keinen Stillstand mehr.", bundle: .main),
            source: .init(label: String(id.dropFirst(eventPrefix.count).prefix(8))), createdAt: now,
        )
    }

    /// The sweep's cadence and idle limit; both can be shortened for an end-to-end check
    /// (`defaults write … cockpit.stall-guard.interval-seconds 120`), never below a minute.
    static func configured(_ key: String, default value: TimeInterval) -> TimeInterval {
        let override = UserDefaults.cockpit.double(forKey: key)
        return override > 0 ? max(60, override) : value
    }

    static var sweepInterval: TimeInterval {
        configured("cockpit.stall-guard.interval-seconds", default: interval)
    }

    static var configuredIdleLimit: TimeInterval {
        configured("cockpit.stall-guard.idle-seconds", default: idleLimit)
    }

    /// The first sweep waits until restore and the other recovery paths had their turn.
    static func isDue(lastSweep: Date?, launchedAt: Date, now: Date, interval: TimeInterval) -> Bool {
        guard now.timeIntervalSince(launchedAt) >= min(interval, 10 * 60) else { return false }
        return now.timeIntervalSince(lastSweep ?? .distantPast) >= interval
    }
}

/// TC#346: a stall of a worker whose process ended is its lead's to settle, not the user's. Q554 stood a day in
/// the user's inbox for a worker the watchdog had reopened once without effect, its delegation still `started`.
extension CockpitStallGuard {
    /// The entries the running sweep keeps in the inbox, before its ledger is saved: hygiene must not archive
    /// an entry the guard has just written while it still reads the previous ledger.
    @MainActor static var publishing: Set<String> = []

    /// The lead takes a reported stall of a session without process that it can settle: its started delegation
    /// (whatever blocks the worker, the lead reassigns the work) or an open goal on a tile without process. A
    /// tile's stop, empty account or foreign owner stay the user's;
    /// a finding the watchdog still acts on itself (a reopen deferred past the sweep's limit) waits.
    static func leadOwns(_ finding: Finding, workerRunning: Bool) -> Bool {
        guard finding.sessionID != nil, !workerRunning, finding.remedy == .report else { return false }
        return finding.kind == .startedWithoutProcess || finding.kind == .closedGoal
    }

    /// The delegation this stall ends: a `started` one whose worker the watchdog already reopened once
    /// without effect (`retried`). A closed tile, a stop or an empty account stay the lead's call (TC#117).
    static func closedDelegation(_ finding: Finding, retried: Set<String>) -> String? {
        guard finding.kind == .startedWithoutProcess, finding.remedy == .report, retried.contains(finding.key)
        else { return nil }
        return finding.subject
    }

    /// Keys of delegation stalls the watchdog would still act on itself and already did once: reported now
    /// only because that action had no effect. A blocker (stop, empty account, closed tile) is never among them.
    static func retried(
        _ delegations: [Delegation], acted: Set<String>, now: Date, idleLimit: TimeInterval,
        asleep: [DateInterval] = [],
    ) -> Set<String> {
        let fresh = assess(
            tiles: [],
            delegations: delegations,
            acted: [],
            now: now,
            idleLimit: idleLimit,
            asleep: asleep,
        )
        return Set(fresh.filter { $0.remedy != .report && acted.contains($0.key) }.map(\.key))
    }

    /// One delivery to the lead per stall episode, and one more once its delegation ended.
    static func leadKey(_ finding: Finding, closed: Bool) -> String {
        "lead|" + finding.key + (closed ? "|ended" : "")
    }

    static func leadNote(_ finding: Finding, closed: Bool) -> String {
        let action = finding.action.isEmpty
            ? "Worker prüfen und die Arbeit neu vergeben oder beenden." : finding.action
        var lines = [
            "[Cockpit-Wächter] Steht still: \(finding.label)", "Grund: \(finding.reason)", "Aktion: \(action)",
        ]
        if closed {
            lines.append("Die Delegation \(finding.subject) ist ohne Ergebnis beendet (ended).")
        }
        return lines.joined(separator: "\n")
    }
}
