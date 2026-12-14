import CoreDomain
import Foundation
import Observation

/// Presentation only: a minimized session remains in the workspace and keeps its native runtime.
@MainActor
@Observable
final class CockpitMinimizedSessions {
    static let shared = CockpitMinimizedSessions()
    static let key = "cockpit.sessions.minimized"

    private(set) var ids: Set<SessionID>
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        ids = Set((defaults.stringArray(forKey: Self.key) ?? []).compactMap {
            UUID(uuidString: $0).map { SessionID(rawValue: $0) }
        })
    }

    func contains(_ id: SessionID) -> Bool {
        ids.contains(id)
    }

    func minimize(_ id: SessionID) {
        guard ids.insert(id).inserted else { return }
        save()
    }

    func restore(_ id: SessionID) {
        guard ids.remove(id) != nil else { return }
        save()
    }

    /// Minimized tiles that left the workspace.
    @discardableResult
    func retain(sessions: Set<SessionID>) -> Int {
        let kept = ids.intersection(sessions)
        guard kept.count != ids.count else { return 0 }
        let dropped = ids.count - kept.count
        ids = kept
        save()
        return dropped
    }

    private func save() {
        defaults.set(ids.map(\.rawValue.uuidString).sorted(), forKey: Self.key)
    }
}
