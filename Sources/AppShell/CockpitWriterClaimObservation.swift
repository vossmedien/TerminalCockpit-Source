import CodexRuntime
import CoreDomain
import Foundation

@MainActor
enum CockpitWriterClaimObservation {
    static var goneSince: [SessionID: Date] = [:]
    static var noted: Set<String> = []
    /// The terminal host's process keys at its last read, nil while unread or unreadable. Read off the
    /// main thread; between reads only this app starts processes, and those have a runtime.
    static var hostKeys: Set<String>? {
        didSet { servedKeys = hostKeys ?? servedKeys }
    }

    /// The last readable inventory, a session-facts input: one unreadable read never reads as "stopped".
    static var servedKeys: Set<String>? {
        didSet { CockpitSessionFactsInputs.changed(oldValue, servedKeys) }
    }

    static var hostReadAt: Date?
    static var hostReading = false
    static let hostReadInterval: TimeInterval = 30
    /// Retained session backends (`account/session` scope) a claim asked about, read with the host.
    static var backends: [String: CodexSessionServerPolicy.RetainedProcessState] = [:]
    static var backendScopes = Set<String>()

    /// A claim's liveness is still being read: admission waits instead of refusing or granting.
    static var evidencePending: Bool {
        hostReadAt == nil || backendScopes.contains { backends[$0] == nil }
    }

    static var reading: Task<Void, Never>?

    /// Waits for a read covering every scope asked about so far (bounded by the host's own timeout).
    static func awaitRead() async {
        refreshHostKeys(force: true)
        await reading?.value
    }

    static func refreshHostKeys(now: Date = Date(), force: Bool = false) {
        guard !hostReading,
              force || hostReadAt.map({ now.timeIntervalSince($0) >= hostReadInterval }) ?? true else { return }
        hostReading = true
        let scopes = backendScopes
        reading = Task {
            let (keys, states) = await Task.detached(priority: .utility) { await readHost(scopes) }.value
            hostKeys = keys
            backends = states
            hostReadAt = Date()
            hostReading = false
            reading = nil
            if backendScopes.contains(where: { states[$0] == nil }) {
                refreshHostKeys(force: true)
            }
        }
    }

    static func hostServes(_ session: SessionID) -> Bool {
        refreshHostKeys()
        return WriterClaimRelease.hostServes(session, keys: hostKeys)
    }

    /// A retained backend may run a native Goal after its frontend ended (`codex-server-<digest>`);
    /// only its proven absence counts as stopped. Unknown account or unread state counts as running.
    static func backendMayRun(_ session: SessionID, account: AccountID?) -> Bool {
        guard let account else { return true }
        let scope = "\(account.rawValue.uuidString)/\(session.rawValue.uuidString)"
        refreshHostKeys(force: backendScopes.insert(scope).inserted)
        return backends[scope] != .absent
    }

    /// Only a read host without this session's process and a proven absent backend rule it out; an
    /// unread or unreadable host and an `unknown` backend still may run it.
    static func processMayRun(_ session: SessionID, account: AccountID) -> Bool {
        let scope = "\(account.rawValue.uuidString)/\(session.rawValue.uuidString)"
        refreshHostKeys(force: backendScopes.insert(scope).inserted)
        guard hostReadAt != nil, let keys = hostKeys, backends[scope] == .absent else { return true }
        return WriterClaimRelease.hostServes(session, keys: keys)
    }

    private enum HostUnreadable: Error {
        case host
    }

    private nonisolated static func readHost(_ scopes: Set<String>) async
        -> (Set<String>?, [String: CodexSessionServerPolicy.RetainedProcessState]) {
        let host = CockpitResourceHostObservation.read()
        var states: [String: CodexSessionServerPolicy.RetainedProcessState] = [:]
        let lookup: @Sendable (String) async throws -> Int32? = { key in
            switch host {
            case .absent: nil
            case let .available(inventory): inventory.sessions.first { $0.key == key }?.processIdentifier
            case .unavailable: throw HostUnreadable.host
            }
        }
        for scope in scopes {
            var state = await CodexSessionServerPolicy.retainedProcessState(scope: scope, lookup: lookup)
            // An aborted start's leftover metadata stays `unknown` there; no process means it never ran.
            if state == .unknown, await CodexSessionServerPolicy.unrecordedStartEnded(scope: scope, lookup: lookup) {
                state = .absent
            }
            states[scope] = state
        }
        return switch host {
        case .absent: ([], states)
        case let .available(inventory): (Set(inventory.sessions.map(\.key)), states)
        case .unavailable: (nil, states)
        }
    }
}
