import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Coordinator infrastructure is never represented by a borrowed workspace-session identity.
/// An external agent is a declared identity with its native thread; it steers only as the operator
/// while the user allows external control, proven per request by `ScheduleControlRequest.origin`.
public enum ScheduleControlSource: Codable, Equatable, Sendable {
    case session(OrchestratorMessageCaller)
    case coordinator(OrchestrationCoordinatorSourceBinding, chat: OrchestrationSchedulingChatAccess)
    case external(agentID: String, threadID: String)

    public init(accountID: String, sessionID: String, threadID: String, cwd: String) {
        self = .session(.init(accountID: accountID, sessionID: sessionID, threadID: threadID, cwd: cwd))
    }

    public var sessionID: String? {
        if case let .session(caller) = self {
            return caller.sessionID
        }
        return nil
    }

    public var accountID: String {
        switch self {
        case let .session(caller): caller.accountID
        case let .coordinator(binding, _): binding.accountID.rawValue.uuidString.lowercased()
        case .external: ""
        }
    }

    public var threadID: String {
        switch self {
        case let .session(caller): caller.threadID
        case let .coordinator(binding, _): binding.threadID
        case let .external(_, threadID): threadID
        }
    }

    public var cwd: String {
        switch self {
        case let .session(caller): caller.cwd
        case let .coordinator(binding, _): binding.workingDirectory
        case .external: ""
        }
    }

    public var isNative: Bool {
        switch self {
        case let .session(caller): caller.isManaged
        case let .coordinator(binding, _): binding.processIdentifier > 0 && binding
            .processStartedAtMicroseconds < 1_000_000
        case .external: false
        }
    }

    public var externalAgentID: String? {
        if case let .external(agentID, _) = self {
            return agentID
        }
        return nil
    }

    /// A native source names its account and directory; an external one a valid agent and its thread.
    var isWellFormed: Bool {
        guard !threadID.isEmpty, threadID.utf8.count <= 256 else { return false }
        if let agent = externalAgentID {
            return ExternalAgentIdentity.isValid(agent)
        }
        return isNative && UUID(uuidString: accountID) != nil && cwd.hasPrefix("/")
    }

    /// Environment identifies a candidate profile; only the actual parent process and birth prove it.
    public static func matchesCoordinatorHelper(
        _ binding: OrchestrationCoordinatorSourceBinding, sourceID: String?,
        ancestors: [Int32] = ProcessAncestry.ancestors(),
        startedAt: (Int32) -> Date? = ProcessAncestry.startDate(of:),
    ) -> Bool {
        let birth = Date(timeIntervalSince1970: Double(binding.processStartedAtSeconds)
            + Double(binding.processStartedAtMicroseconds) / 1_000_000)
        return sourceID.flatMap(UUID.init(uuidString:)) == binding.sourceID
            && ancestors.contains(binding.processIdentifier) && startedAt(binding.processIdentifier) == birth
    }
}
