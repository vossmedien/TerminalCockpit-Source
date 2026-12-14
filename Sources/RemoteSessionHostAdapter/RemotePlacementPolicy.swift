import Foundation

/// Which CLI a remote session runs: Claude (stage 1) or OpenCode (delegation 3d7927fd).
public enum RemoteRuntime: String, Codable, Equatable, Sendable {
    case claude
    case openCode
}

/// Decides whether a new session runs on the other Mac (ADR 0063). Anything uncertain keeps it on
/// this Mac, where it starts exactly as before; the rule never moves a running session.
public struct RemotePlacementPolicy: Equatable, Sendable {
    public enum Decision: Equatable, Sendable {
        case remote
        case local(String)
    }

    public struct Request: Equatable, Sendable {
        public var enabled: Bool
        public var isWorker: Bool
        public var isProjectLead: Bool
        public var usesAPIAccount: Bool
        public var projectAllowed: Bool
        public var runtime: RemoteRuntime
        /// False for a model that needs no sign-in there (OpenCode's free models).
        public var requiresLogin: Bool
        /// True when the delegator asked for this Mac (`placement: local`); checked before anything else.
        public var requiresLocal: Bool

        public init(
            enabled: Bool, isWorker: Bool, isProjectLead: Bool, usesAPIAccount: Bool, projectAllowed: Bool,
            runtime: RemoteRuntime = .claude, requiresLogin: Bool = true, requiresLocal: Bool = false,
        ) {
            self.enabled = enabled
            self.isWorker = isWorker
            self.isProjectLead = isProjectLead
            self.usesAPIAccount = usesAPIAccount
            self.projectAllowed = projectAllowed
            self.runtime = runtime
            self.requiresLogin = requiresLogin
            self.requiresLocal = requiresLocal
        }
    }

    public var maximumSessions: Int
    public var cpuLimit: Double

    /// Why a site refused for want of the account's sign-in there; the app turns it into one inbox entry.
    public static let notSignedIn = "account not signed in"

    /// Whether `reason` (as `RemoteSessionService.place` reports it) is a missing sign-in.
    public static func isNotSignedIn(_ reason: String) -> Bool {
        reason == "\(Decision.local(notSignedIn))"
    }

    public init(maximumSessions: Int = 12, cpuLimit: Double = 0.95) {
        self.maximumSessions = maximumSessions
        self.cpuLimit = cpuLimit
    }

    /// Checks that need no other Mac; only `.remote` is worth a probe.
    public func candidate(_ request: Request) -> Decision {
        guard !request.requiresLocal else { return .local("delegator asked for this Mac") }
        guard request.enabled else { return .local("disabled") }
        guard request.isWorker, !request.isProjectLead else { return .local("not a worker") }
        guard !request.usesAPIAccount else { return .local("API account") }
        guard request.projectAllowed else { return .local("project not enabled") }
        return .remote
    }

    public func decide(_ request: Request, state: RemoteHostState) -> Decision {
        let first = candidate(request)
        guard first == .remote else { return first }
        if state.gameMode {
            return .local("game mode")
        }
        if state.cpuBusy >= cpuLimit {
            return .local("cpu \(Int(state.cpuBusy * 100)) %")
        }
        if state.sessionCount >= maximumSessions {
            return .local("\(state.sessionCount) sessions")
        }
        switch request.runtime {
        case .claude:
            guard state.claudePath != nil else { return .local("claude missing") }
        case .openCode:
            guard state.opencodePath != nil else { return .local("opencode missing") }
        }
        guard state.accountSignedIn || !request.requiresLogin else { return .local(Self.notSignedIn) }
        // The placement log names the tools; the worker goes to the next host or stays here (TC#256).
        guard state.missingTools.isEmpty else {
            return .local("tools missing: \(state.missingTools.joined(separator: ", "))")
        }
        return .remote
    }
}
