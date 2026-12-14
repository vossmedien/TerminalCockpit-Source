import CoreDomain
import Foundation

/// The watchdog's own measure of movement for tiles without a transcript (Codex, OpenCode): their own goal
/// work changes no input or use time, so a tile working alone for hours would look silent between two turns.
/// Each minute pass notes what such a tile shows (busy, turn state, process); the time that view last
/// changed counts as its activity. The dates outlive a restart in the ledger: a tile first seen in this run
/// keeps its stored date and only a change it shows from then on moves it.
@MainActor
enum CockpitStallGuardActivity {
    static var seen: [SessionID: (fingerprint: String, since: Date)] = [:]
    /// The ledger's dates, read once per run before the first observation; nil until then.
    static var restored: [SessionID: Date]?
    /// When the dates last went to the ledger. Only the hourly sweep wrote them, so a restart in between
    /// dated a tile that came up after that sweep from the restart (#119 rest); now at most this old.
    static var savedAt: Date?
    nonisolated static let saveInterval: TimeInterval = 10 * 60

    static func isSaveDue(now: Date) -> Bool {
        guard restored != nil, !seen.isEmpty else { return false }
        return now.timeIntervalSince(savedAt ?? .distantPast) >= saveInterval
    }

    static func observe(_ id: SessionID, fingerprint: String, now: Date) {
        guard let known = seen[id] else {
            seen[id] = (fingerprint, restored?[id] ?? now)
            return
        }
        if known.fingerprint != fingerprint {
            seen[id] = (fingerprint, now)
        }
    }

    /// When the tile last showed a change; nil for a tile never observed (a closed one).
    static func lastChange(_ id: SessionID) -> Date? {
        seen[id]?.since
    }

    static var stored: [String: Date] {
        Dictionary(uniqueKeysWithValues: seen.map { ($0.key.rawValue.uuidString, $0.value.since) })
    }
}

extension CockpitRootView {
    /// Once a minute from the watchdog slot; reads only state already in memory after the first pass.
    func observeStallActivity(now: Date = Date()) async {
        if CockpitStallGuardActivity.restored == nil {
            let stored = await Task.detached(priority: .utility) { CockpitStallGuardLedger.load().activity }.value
            CockpitStallGuardActivity.restored = Dictionary(uniqueKeysWithValues: (stored ?? [:]).compactMap { entry in
                UUID(uuidString: entry.key).map { (SessionID(rawValue: $0), entry.value) }
            })
        }
        let statuses = sessionPresentationFacts().statuses
        let observed = workspaceSessions.filter { !$0.isClaudeSession && workspaceTiles.isVisible($0.id) }
        let ids = Set(observed.map(\.id))
        CockpitStallGuardActivity.seen = CockpitStallGuardActivity.seen.filter { ids.contains($0.key) }
        for session in observed {
            let snapshot = orchestration?.liveSnapshots[session.id]
            // A busy tile changes its view every pass: its activity is now.
            let busy = statuses[session.id]?.isBusy == true
            let fingerprint = [
                busy ? "busy-\(now.timeIntervalSince1970)" : "idle",
                runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true ? "running" : "stopped",
                snapshot?.revision ?? "", snapshot?.activeTurnID ?? "", snapshot?.lastCompletedTurnID ?? "",
            ].joined(separator: "|")
            CockpitStallGuardActivity.observe(session.id, fingerprint: fingerprint, now: now)
        }
    }
}

extension CockpitRootView {
    /// Between two sweeps the observed dates go to the ledger every ten minutes, read-modify-write of the
    /// activity alone; the sweep in the same slot runs after this and writes them again.
    func persistStallActivityIfDue(now: Date = Date()) async {
        guard !CockpitStallGuardRun.sweeping, CockpitStallGuardActivity.isSaveDue(now: now) else { return }
        CockpitStallGuardActivity.savedAt = now
        let activity = CockpitStallGuardActivity.stored
        await Task.detached(priority: .utility) {
            var ledger = CockpitStallGuardLedger.load()
            ledger.activity = activity
            ledger.save()
        }.value
    }
}
