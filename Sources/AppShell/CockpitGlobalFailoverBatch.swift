import CoreDomain
import Foundation

/// A global fallback applies once to the bindings present at its trigger, never future sessions.
struct CockpitGlobalFailoverBatch: Codable, Equatable {
    struct Binding: Codable, Equatable {
        let sessionID: SessionID
        let accountID: AccountID
        let threadID: String?

        init(_ session: WorkspaceSession) {
            sessionID = session.id
            accountID = session.accountID
            threadID = session.threadID
        }
    }

    let policy: CockpitAccountExhaustionFallbackPolicy
    let bindings: [Binding]
    let coordinatorAccountID: AccountID?
    let coordinatorThreadID: String?
    private(set) var completed: Set<SessionID> = []
    private(set) var coordinatorCompleted = false

    static let key = "cockpit.sessions.global-failover-binding-batch.v1"

    func contains(_ session: WorkspaceSession) -> Bool {
        !completed.contains(session.id) && bindings.contains(Binding(session))
    }

    mutating func complete(_ id: SessionID) {
        completed.insert(id)
    }

    mutating func completeCoordinator() {
        coordinatorCompleted = true
    }

    static func load(defaults: UserDefaults = .cockpit) -> Self? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(defaults: UserDefaults = .cockpit) throws {
        let data = try JSONEncoder().encode(self)
        defaults.set(data, forKey: Self.key)
        guard defaults.synchronize(), defaults.data(forKey: Self.key) == data else {
            throw CockpitGlobalStopPolicyError.persistenceReadbackMismatch
        }
    }
}
