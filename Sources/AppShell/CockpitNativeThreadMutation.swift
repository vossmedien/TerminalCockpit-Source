import CoreDomain

/// The automatic fallback and user controls must not replace one terminal concurrently.
@MainActor
enum CockpitNativeThreadMutation {
    private static var sessions = Set<SessionID>()

    static func begin(_ id: SessionID) throws {
        guard sessions.insert(id).inserted else {
            throw NativeControlError("Für diese Session läuft bereits eine Account- oder Modellumstellung.")
        }
    }

    static func end(_ id: SessionID) {
        sessions.remove(id)
    }

    static func isInProgress(_ id: SessionID) -> Bool {
        sessions.contains(id)
    }
}
