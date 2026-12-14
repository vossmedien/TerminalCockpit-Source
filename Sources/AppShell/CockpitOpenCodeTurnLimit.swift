import CoreDomain
import Foundation

/// A provider limit that a *running* OpenCode turn reported. The detection reads only the export's
/// structured error fields. One entry belongs to one tile, its account, its thread and the marker of
/// that very error — so an older 429 in the history never starts a second episode, also not after the
/// episode ended with a switch or after a restart (review 1 and 3, 3.11.2026).
@MainActor
enum CockpitOpenCodeTurnLimit {
    struct Observation: Equatable {
        let accountID: AccountID
        let threadID: String
        let marker: String
        let observedAt: Date
    }

    /// The export is a CLI process and a limit only shows once the turn ended: one read per tile and
    /// interval keeps the question loop cheap while still catching the running turn.
    static let readInterval: TimeInterval = 60
    /// How long a read limit counts without a switch: a user who keeps working on the account keeps
    /// the tile limited until a switch or a later turn ends the episode.
    static let episodeLifetime: TimeInterval = 60 * 60
    /// Markers already handled per tile, so the same native error cannot start another episode —
    /// neither after its switch nor after a restart.
    static let handledKey = "cockpit.opencode.handled-turn-limits"

    /// An input of the session facts (`CockpitSessionFactsInputs`).
    private(set) static var observations: [SessionID: Observation] = [:] {
        didSet { CockpitSessionFactsInputs.changed(oldValue, observations) }
    }

    private(set) static var lastRead: [SessionID: Date] = [:]

    /// The tile itself is limited: same account, same thread, same episode.
    static func isLimited(_ session: WorkspaceSession, now: Date = CockpitFactsClock.now) -> Bool {
        guard let observation = observations[session.id], let threadID = session.threadID,
              observation.accountID == session.accountID, observation.threadID == threadID
        else { return false }
        return CockpitFactsClock.within(episodeLifetime, of: observation.observedAt, now: now, closed: false)
    }

    /// Records the limit of the tile's own turn; `true` only for a marker this tile has not handled
    /// yet. The account is marked in the one existing window, exactly as the start rule reads it.
    @discardableResult
    static func note(
        _ session: WorkspaceSession, marker: String, now: Date = Date(), defaults: UserDefaults = .cockpit,
    ) -> Bool {
        guard let threadID = session.threadID else { return false }
        guard handled(session, defaults: defaults) != marker else { return false }
        if let existing = observations[session.id], existing.marker == marker,
           existing.accountID == session.accountID, existing.threadID == threadID {
            return false
        }
        observations[session.id] = Observation(
            accountID: session.accountID, threadID: threadID, marker: marker, observedAt: now,
        )
        OpenCodeFreeLimitState.noteLimit(account: session.accountID, now: now, defaults: defaults)
        return true
    }

    /// The switch applied: this episode is over. The error that caused it stays handled, so the same
    /// 429 cannot start another one; the target's own next limit carries a new marker and does.
    static func endEpisode(_ session: WorkspaceSession, defaults: UserDefaults = .cockpit) {
        guard let observation = observations.removeValue(forKey: session.id) else { return }
        var stored = defaults.dictionary(forKey: handledKey) as? [String: String] ?? [:]
        stored[session.id.rawValue.uuidString] = observation.marker
        defaults.set(stored, forKey: handledKey)
    }

    /// A turn ended without a provider limit: the episode is over, nothing was switched.
    static func clear(_ id: SessionID) {
        observations[id] = nil
    }

    /// One read per tile and interval; reviewed decisions only, never a wall-clock race.
    static func mayRead(_ id: SessionID, now: Date = Date()) -> Bool {
        lastRead[id].map { now.timeIntervalSince($0) >= readInterval } ?? true
    }

    static func markRead(_ id: SessionID, now: Date = Date()) {
        lastRead[id] = now
    }

    /// An episode ends with the tile that carried it.
    static func retain(_ live: Set<SessionID>, defaults: UserDefaults = .cockpit) {
        observations = observations.filter { live.contains($0.key) }
        lastRead = lastRead.filter { live.contains($0.key) }
        var stored = defaults.dictionary(forKey: handledKey) as? [String: String] ?? [:]
        let liveKeys = Set(live.map(\.rawValue.uuidString))
        if stored.keys.contains(where: { !liveKeys.contains($0) }) {
            stored = stored.filter { liveKeys.contains($0.key) }
            defaults.set(stored, forKey: handledKey)
        }
    }

    private static func handled(_ session: WorkspaceSession, defaults: UserDefaults) -> String? {
        (defaults.dictionary(forKey: handledKey) as? [String: String])?[session.id.rawValue.uuidString]
    }

    /// Test seam: forget the in-memory state for one tile, keep the persisted handled markers.
    static func forget(_ id: SessionID) {
        observations[id] = nil
        lastRead[id] = nil
    }
}
