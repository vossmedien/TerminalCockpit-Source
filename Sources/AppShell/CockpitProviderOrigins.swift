import CoreDomain
import Foundation

/// The Codex thread a tile showed before it switched to Claude, so it can switch back.
struct CockpitProviderOrigin: Codable, Equatable {
    let accountID: AccountID
    let account: String
    let threadID: String
    let model: String
    let reasoning: String
    /// The switch paused the thread's goal; going back resumes it.
    var goalWasPaused: Bool?
}

@MainActor
enum CockpitProviderOrigins {
    static let key = "cockpit.sessions.provider-origins"

    static func remember(_ session: WorkspaceSession, goalWasPaused: Bool, defaults: UserDefaults = .cockpit) {
        guard session.providerDescriptor.supportsCodexGoalProtocol, let threadID = session.threadID else { return }
        var stored = all(defaults)
        stored[session.id.rawValue.uuidString] = .init(
            accountID: session.accountID, account: session.account, threadID: threadID,
            model: session.model, reasoning: session.reasoning, goalWasPaused: goalWasPaused,
        )
        save(stored, defaults)
    }

    static func origin(for sessionID: SessionID, defaults: UserDefaults = .cockpit) -> CockpitProviderOrigin? {
        all(defaults)[sessionID.rawValue.uuidString]
    }

    static func forget(_ sessionID: SessionID, defaults: UserDefaults = .cockpit) {
        var stored = all(defaults)
        stored[sessionID.rawValue.uuidString] = nil
        save(stored, defaults)
    }

    /// Origins of sessions that left the workspace; a live tile keeps its way back.
    @discardableResult
    static func retain(sessions: Set<SessionID>, defaults: UserDefaults = .cockpit) -> Int {
        let stored = all(defaults)
        let kept = stored.filter { identifier, _ in
            guard let uuid = UUID(uuidString: identifier) else { return false }
            return sessions.contains(SessionID(rawValue: uuid))
        }
        guard kept.count != stored.count else { return 0 }
        save(kept, defaults)
        return stored.count - kept.count
    }

    private static let decoded = DefaultsDecodeCache<[String: CockpitProviderOrigin]>()

    private static func all(_ defaults: UserDefaults) -> [String: CockpitProviderOrigin] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return decoded.value(data, defaults: defaults) {
            try JSONDecoder().decode([String: CockpitProviderOrigin].self, from: $0)
        } ?? [:]
    }

    private static func save(_ stored: [String: CockpitProviderOrigin], _ defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: key)
        }
    }
}

extension WorkspaceSession {
    func switchedToCodex(
        accountID: AccountID, account: String, threadID: String, model: String, reasoning: String,
        provider: RuntimeProviderID = .codex,
    ) -> WorkspaceSession {
        WorkspaceSession(
            id: id, threadID: threadID, projectID: projectID, accountID: accountID, historyAccountID: historyAccountID,
            project: project,
            session: session == "Claude · \(ClaudeSessionSupport.title(for: self.model))"
                ? "Codex · \(model)" : session, account: account, model: model, reasoning: reasoning,
            permissions: permissions, memory: memory, computerUsePolicy: computerUsePolicy, path: path,
            activity: .starting, instructions: instructions, transcript: [], updatedAt: Date(), restoration: .pending,
            handoffOrigin: handoffOrigin, provider: provider,
        )
    }
}

/// The dialog promises a return to the earlier thread; when the provider could not load it and a
/// new thread took the work, the user learns that instead of reading a return that did not happen.
enum ClaudeReturnThread {
    static func notice(requested: String?, received: String) -> ProjectNotice? {
        guard let requested, requested != received else { return nil }
        return ProjectNotice(
            title: String(localized: "Neuer Thread statt Rückkehr", bundle: .main),
            message: String(localized: "Der frühere Thread \(requested) ließ sich nicht laden. ", bundle: .main)
                + String(localized: "Die Arbeit läuft mit Verlauf in \(received) weiter.", bundle: .main),
        )
    }
}
