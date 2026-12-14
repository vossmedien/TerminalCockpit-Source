import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import ReleaseChannelFeature

/// A finished result the user has not looked at yet. It stays on the tile across restarts until the
/// session is focused, explicitly marked seen, or starts new work. It is not a second notification:
/// the existing notices and completion announcements keep their own paths.
@MainActor
@Observable
final class CockpitSessionResults {
    enum Kind: String, Equatable, Sendable {
        case goalComplete
        case failed
        case question
        case finished

        var title: String {
            switch self {
            case .goalComplete: String(localized: "Ziel erreicht", bundle: .main)
            case .failed: String(localized: "Fehler", bundle: .main)
            case .question: String(localized: "Frage", bundle: .main)
            case .finished: String(localized: "Ergebnis", bundle: .main)
            }
        }
    }

    struct Entry: Equatable {
        let kind: Kind
        let at: Date
    }

    static let shared = CockpitSessionResults()
    static let key = "cockpit.session-results.unread"

    @ObservationIgnored private let defaults: UserDefaults
    private(set) var entries: [SessionID: Entry] = [:] {
        didSet { save() }
    }

    /// The status at the previous observation; only a transition produces a result.
    @ObservationIgnored private var last: [SessionID: SessionStatus] = [:]

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        entries = Self.load(defaults)
        save()
    }

    /// One call per status refresh. Busy work supersedes an older unread result; a later rest that
    /// follows work records the new result. A failure and an open question count even when the
    /// session was resting before, because both need the user.
    func observe(
        _ current: [SessionID: SessionStatus], focused: SessionID? = nil, now: Date = Date(),
    ) {
        // Works on a copy so an unchanged snapshot neither persists nor invalidates observers.
        var updated = entries
        for (id, status) in current {
            let previous = last[id]
            if id == focused || status.isBusy {
                updated[id] = nil
            } else if let previous, previous != status, let kind = Self.result(status, after: previous) {
                updated[id] = Entry(kind: kind, at: now)
            }
            last[id] = status
        }
        last = last.filter { current[$0.key] != nil }
        if updated != entries {
            entries = updated
        }
    }

    private static func result(_ status: SessionStatus, after previous: SessionStatus) -> Kind? {
        switch status {
        case .done where previous.isBusy: .goalComplete
        case .failed: .failed
        case .waiting: .question
        case .ready where previous.isBusy: .finished
        default: nil
        }
    }

    func markSeen(_ id: SessionID) {
        guard entries[id] != nil else { return }
        entries[id] = nil
    }

    /// The tile's accessible label, nil when the result is seen or absent.
    func label(for id: SessionID) -> String? {
        entries[id].map { String(localized: "Ungelesen: \($0.kind.title)", bundle: .main) }
    }

    func entry(for id: SessionID) -> Entry? {
        entries[id]
    }

    private func save() {
        let plist = Dictionary(uniqueKeysWithValues: entries.map { id, entry in
            (id.rawValue.uuidString, [
                "kind": entry.kind.rawValue,
                "at": entry.at.timeIntervalSince1970,
            ] as [String: Any])
        })
        defaults.set(plist, forKey: Self.key)
    }

    /// Unread results of sessions that left the workspace: nobody can look at them again.
    @discardableResult
    func retain(sessions: Set<SessionID>) -> Int {
        let kept = entries.filter { sessions.contains($0.key) }
        guard kept.count != entries.count else { return 0 }
        let dropped = entries.count - kept.count
        entries = kept
        return dropped
    }

    private static func load(_ defaults: UserDefaults) -> [SessionID: Entry] {
        let plist = defaults.dictionary(forKey: key) as? [String: [String: Any]] ?? [:]
        return Dictionary(uniqueKeysWithValues: plist.compactMap { key, value -> (SessionID, Entry)? in
            guard let uuid = UUID(uuidString: key),
                  let kind = (value["kind"] as? String).flatMap(Kind.init(rawValue:)),
                  let at = value["at"] as? Double
            else { return nil }
            return (SessionID(rawValue: uuid), Entry(kind: kind, at: Date(timeIntervalSince1970: at)))
        })
    }
}
