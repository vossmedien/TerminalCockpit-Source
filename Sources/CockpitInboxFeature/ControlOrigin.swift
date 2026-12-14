import CoreDomain
import CryptoKit
import Foundation

/// Where a steering request (runtime switch, goal, stop/close, reopen/resume, answer, launch hold)
/// came from. Every request type has it as a stored field; `SessionControlAuthority.admit` sets it in
/// the helper and checks it again in the app right before the effect.
///
/// A file without `origin`, or with one this build cannot read, decodes as `.legacy`, and `.legacy`
/// is written as no `origin` at all. Legacy is the least trusted origin: it is never the local
/// operator, so the app refuses it right before the effect (`ORIGIN_MISSING`).
public enum ControlOrigin: Sendable {
    /// A Cockpit tile, bound by its capability or process (`SessionControlAuthority.managedSelf`).
    case managed(sessionID: String)
    /// A declared external agent or the helper CLI (`localCLIAgentID`), with the user's setting and
    /// token; `proof` binds the token to exactly this request (`ControlProof`).
    case external(agentID: String, proof: String)
    /// A producer inside the app itself (orchestrator reopen, auto recovery, limit switch).
    case app
    /// An old file without origin. Never authority for anything.
    case legacy

    /// The helper CLI's identity: it steers like an external operator, with setting and token.
    public static let localCLIAgentID = "local-cli"

    /// The form that is written and compared: a managed tile by its lowercase UUID; anything a
    /// decoder would not accept is `.legacy`. So encoding and decoding give back an equal origin,
    /// and a waiting request keeps its intent whatever spelling its producer used.
    var canonical: Self {
        switch self {
        case let .managed(sessionID):
            UUID(uuidString: sessionID) == nil ? .legacy : .managed(sessionID: sessionID.lowercased())
        case let .external(agentID, proof):
            ExternalAgentIdentity.isValid(agentID) && ControlProof.isWellFormed(proof) ? self : .legacy
        case .app, .legacy:
            self
        }
    }
}

extension ControlOrigin: Hashable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs.canonical, rhs.canonical) {
        case let (.managed(left), .managed(right)): left == right
        case let (.external(leftAgent, leftProof), .external(rightAgent, rightProof)):
            leftAgent == rightAgent && leftProof == rightProof
        case (.app, .app), (.legacy, .legacy): true
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch canonical {
        case let .managed(sessionID): hasher.combine(0); hasher.combine(sessionID)
        case let .external(agentID, proof): hasher.combine(1); hasher.combine(agentID); hasher.combine(proof)
        case .app: hasher.combine(2)
        case .legacy: hasher.combine(3)
        }
    }
}

extension ControlOrigin: Codable {
    private enum CodingKeys: String, CodingKey {
        /// One-word keys survive `convertToSnakeCase` (launch-hold files) unchanged.
        case kind, session, agent, proof
    }

    /// Never throws: anything unreadable becomes `.legacy`, so one bad file cannot block a listing.
    public init(from decoder: any Decoder) throws {
        self = (try? Self.decode(decoder)) ?? .legacy
    }

    private static func decode(_ decoder: any Decoder) throws -> Self {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "managed":
            return try Self.managed(sessionID: container.decode(String.self, forKey: .session)).canonical
        case "external":
            let agent = try container.decode(String.self, forKey: .agent)
            return try Self.external(agentID: agent, proof: container.decode(String.self, forKey: .proof)).canonical
        case "app":
            return .app
        default:
            return .legacy
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch canonical {
        case let .managed(sessionID):
            try container.encode("managed", forKey: .kind)
            try container.encode(sessionID, forKey: .session)
        case let .external(agentID, proof):
            try container.encode("external", forKey: .kind)
            try container.encode(agentID, forKey: .agent)
            try container.encode(proof, forKey: .proof)
        case .app:
            try container.encode("app", forKey: .kind)
        case .legacy:
            try container.encode("legacy", forKey: .kind)
        }
    }
}

public extension KeyedDecodingContainer {
    /// A missing or `null` origin is an old file: `.legacy`. The synthesized `Codable` of every
    /// request type picks this overload, so none of them needs a hand-written decoder.
    func decode(_: ControlOrigin.Type, forKey key: Key) throws -> ControlOrigin {
        try decodeIfPresent(ControlOrigin.self, forKey: key) ?? .legacy
    }
}

public extension KeyedEncodingContainer {
    /// Legacy is the absence of an origin, so a legacy request keeps the old bytes: the inbox compares
    /// a waiting file's intent with the re-encoded request, and an older helper's file must still be
    /// claimed. Every real origin (managed, external, app) is always written.
    mutating func encode(_ value: ControlOrigin, forKey key: Key) throws {
        guard value.canonical != .legacy else { return }
        try encodeIfPresent(Optional(value.canonical), forKey: key)
    }
}

/// What a proof is bound to. The request ID is a fresh UUID per intent, so a proof never fits a
/// second request; `kind` separates stop from close and reopen from resume.
public enum ControlKind: String, Sendable, CaseIterable {
    case runtimeSwitch = "runtime_switch"
    case sessionGoal = "session_goal"
    case sessionGoalClear = "session_goal_clear"
    case sessionStop = "session_stop"
    case sessionClose = "session_close"
    case sessionReopen = "session_reopen"
    case sessionResumeGoal = "session_resume_goal"
    case sessionAnswer = "session_answer"
    case launchHold = "launch_hold"
    case workflowTaskArchive = "workflow_task_archive"
    case workflowOrphanArchive = "workflow_orphan_archive"
    case workflowOrphanUnarchive = "workflow_orphan_unarchive"
    /// `cockpit_tasks close_stalled`: named delegations without a result end with the caller's reason.
    case delegationStallClose = "delegation_stall_close"
    /// One `cockpit_schedule_*` request; its target binds the operation and the payload's digest.
    case scheduleControl = "schedule_control"
}

public struct ControlBinding: Equatable, Sendable {
    public let requestID: String
    public let kind: ControlKind
    /// The tile ID or prefix, a runtime switch scope word, or the launch-hold mode.
    public let target: String

    public init(requestID: String, kind: ControlKind, target: String) {
        self.requestID = requestID
        self.kind = kind
        self.target = target
    }

    /// `requestID|kind|target`; the request ID is a UUID and the kind a fixed word, so the text is unambiguous.
    var message: String {
        "\(requestID.lowercased())|\(kind.rawValue)|\(target.lowercased())"
    }
}

/// HMAC-SHA256(token, `requestID|kind|target`) as lowercase hex. The helper makes it from the
/// user's control token; the app verifies it with its own copy, so a revoked or rotated token stops
/// a queued request. The proof reveals nothing about the token and may stand in a receipt.
public enum ControlProof {
    public static func make(token: String, binding: ControlBinding) -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        let code = HMAC<SHA256>.authenticationCode(for: Data(binding.message.utf8), using: key)
        return code.map { String(format: "%02x", $0) }.joined()
    }

    public static func verify(_ proof: String, token: String, binding: ControlBinding) -> Bool {
        constantTimeEquals(make(token: token, binding: binding), proof)
    }

    /// Compares every byte (only the length is checked first), so the time taken does not tell how
    /// many leading characters were right. The token check uses it too.
    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8), right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func isWellFormed(_ proof: String) -> Bool {
        proof.utf8.count == 64 && proof.allSatisfy { "0123456789abcdef".contains($0) }
    }
}

/// A steering request the authority can check: its origin and what its proof must be bound to.
public protocol ControlledRequest {
    var id: String { get }
    var origin: ControlOrigin { get }
    var controlBinding: ControlBinding { get }
}

extension RuntimeSwitchRequest: ControlledRequest {
    public var controlBinding: ControlBinding {
        .init(requestID: id, kind: .runtimeSwitch, target: session)
    }
}

extension SessionGoalRequest: ControlledRequest {
    public var controlBinding: ControlBinding {
        .init(requestID: id, kind: clear == true ? .sessionGoalClear : .sessionGoal, target: session)
    }
}

extension SessionStopRequest: ControlledRequest {
    public var controlBinding: ControlBinding {
        .init(requestID: id, kind: closesTile == true ? .sessionClose : .sessionStop, target: sessionID)
    }
}

extension SessionReopenRequest: ControlledRequest {
    public var controlBinding: ControlBinding {
        .init(
            requestID: id, kind: resumeGoalCreatedAt == nil ? .sessionReopen : .sessionResumeGoal, target: sessionID,
        )
    }
}

extension SessionDialogAnswerRequest: ControlledRequest {
    public var controlBinding: ControlBinding {
        .init(requestID: id, kind: .sessionAnswer, target: session)
    }
}

extension LaunchHoldRequest: ControlledRequest {
    public var controlBinding: ControlBinding {
        .init(requestID: id, kind: .launchHold, target: mode.rawValue)
    }
}
