import CoreDomain
import CryptoKit
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

/// Who may queue a steering request (runtime switch, goal, stop, reopen, project creation) through the MCP helper.
/// `admit` is the one check for every steering request: in the helper before anything is written (it
/// also names the request's `ControlOrigin`), and in the app right before the effect (`admit(queued:)`).
/// The MCP tools and the helper CLI (as `local-cli`, proof from `COCKPIT_CONTROL_TOKEN`) both admit here;
/// a request without an origin (`.legacy`, an old file) is refused before its effect (`ORIGIN_MISSING`).
///
/// The request files carry no caller for runtime switches and goals, and the app executes them
/// like the "Sessions zentral steuern" sheet. So the helper decides here, before anything is
/// written: a bound tile steers only itself, and an external agent acts as the operator only
/// while the user has switched on "Externe Agenten dürfen Sessions steuern" (default off).
/// One exception names its caller in the request, and the app decides it with its worker links:
/// a tile switching the runtime of its own linked worker (`workerSwitchCaller`).
/// Ceiling: the inbox is a user-writable folder, so this is a policy gate for MCP callers, not a
/// sandbox against a process that already runs the CLI as the same user.
public enum SessionControlAuthority: Equatable, Sendable {
    /// The user allowed external agents; the request takes the CLI's operator path.
    case externalOperator(agentID: String)
    /// A tile bound by its ID or process; it may name only itself, or a worker for the app to check.
    case managedSelf(sessionID: String)

    public static func resolve(
        externalAgentID: String?, hints: SessionInsightHints, snapshot: SessionInsightSnapshot?,
        now: Date = Date(), controlToken explicitToken: String? = nil,
        capabilityDirectory: URL = SessionCapabilityProof.directory,
        environment: [String: String] = ProcessInfo.processInfo.environment,
    ) throws -> Self {
        guard let snapshot else {
            throw SessionControlRefusal.cockpitNotRunning
        }
        switch snapshot.freshness(now: now) {
        case .current:
            break
        case let .aging(age):
            throw SessionControlRefusal.cockpitUnresponsive(pid: snapshot.appProcess, age: age)
        case .appGone:
            throw SessionControlRefusal.cockpitNotRunning
        }
        if let agent = externalAgentID {
            try requireExternalCaller(agentID: agent, hints: hints, snapshot: snapshot)
            guard snapshot.externalAgentsMayControlSessions == true else {
                throw SessionControlRefusal.externalNotAllowed
            }
            let token = controlToken(explicit: explicitToken, environment: environment)
            guard let hash = snapshot.externalControlTokenHash,
                  let token, Self.matchesControlToken(token, hash: hash) else {
                throw SessionControlRefusal.controlTokenRequired
            }
            return .externalOperator(agentID: agent)
        }
        // A tile's own capability wins over its self-declared hints. A forged token is refused
        // without explanation; a helper without one keeps the pre-existing legacy path.
        if let capability = try capabilityAuthority(
            hints: hints, snapshot: snapshot, directory: capabilityDirectory,
        ) {
            return capability
        }
        if let ambiguity = SessionInsightCaller.processAmbiguity(hints, in: snapshot.sessions) {
            throw SessionControlRefusal.ambiguousOwner(ambiguity.reason)
        }
        guard let caller = SessionInsightCaller.resolve(hints, in: snapshot.sessions), caller.mayControl,
              caller.entry.accountID?.lowercased() == hints.accountID?.lowercased() else {
            throw SessionControlRefusal.unboundCaller
        }
        return .managedSelf(sessionID: caller.entry.id.lowercased())
    }

    /// Nil means "no capability", so the legacy hint path decides. Only a token with our key id
    /// and a published hash names a session; anything else is refused without detail.
    private static func capabilityAuthority(
        hints: SessionInsightHints, snapshot: SessionInsightSnapshot, directory: URL,
    ) throws -> Self? {
        guard let sessionID = hints.sessionID,
              let token = SessionCapabilityProof.token(forSession: sessionID, directory: directory) else {
            return nil
        }
        switch SessionCapabilityProof.judge(token: token, snapshot: snapshot, directory: directory) {
        case let .verified(id):
            guard snapshot.sessions.contains(where: { $0.id.lowercased() == id.lowercased() }) else {
                throw SessionControlRefusal.unboundCaller
            }
            return .managedSelf(sessionID: id.lowercased())
        case .forged:
            throw SessionControlRefusal.forgedCapability
        case .legacy:
            return nil
        }
    }

    /// A declared external identity from a helper outside every tile and the app. Information
    /// (`cockpit_note`) needs only this; steering additionally needs the user's control setting.
    public static func requireExternalCaller(
        agentID: String, hints: SessionInsightHints, snapshot: SessionInsightSnapshot,
    ) throws {
        guard ExternalDelegationReceipt.isValidAgentID(agentID) else { throw SessionControlRefusal.invalidAgent }
        // A helper inside a tile or below the app never borrows an external identity.
        let managed = Set(snapshot.sessions.compactMap(\.process) + [snapshot.appProcess])
        guard hints.sessionID == nil, managed.isDisjoint(with: hints.processAncestors) else {
            throw SessionControlRefusal.managedCaller
        }
    }

    /// Constant-time comparison of the user-issued token against the published hash.
    static func matchesControlToken(_ token: String, hash: String) -> Bool {
        let digest = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        return ControlProof.constantTimeEquals(digest, hash.lowercased())
    }

    /// The field wins over the environment, as in every token-checked tool.
    public static func controlToken(
        explicit: String?, environment: [String: String] = ProcessInfo.processInfo.environment,
    ) -> String? {
        explicit ?? environment["COCKPIT_CONTROL_TOKEN"]
    }

    /// `target` is a tile ID (full, or a prefix as `cockpit_sessions` shows it) or one of the runtime
    /// switch scopes (`alle`, `leads`, `orchestrator`). A prefix of the caller's own ID names the
    /// caller; whether the prefix is ambiguous across all tiles is decided by the app.
    public func allows(target: String) -> Bool {
        switch self {
        case .externalOperator: return true
        case let .managedSelf(sessionID):
            let reference = target.lowercased()
            return !reference.isEmpty && (reference == sessionID || sessionID.hasPrefix(reference))
        }
    }

    /// The caller a runtime switch for another tile carries, or nil when it needs none (operator path,
    /// own tile). The snapshot shows which tiles work for a delegation but not for whom, so a bound
    /// tile may pass on a worker only, and the app decides with its worker links whether that worker
    /// is the caller's own. Every other foreign target, scope words included, is refused here, unstored.
    public func workerSwitchCaller(
        target: String, sessions: @autoclosure () -> [SessionInsightEntry],
    ) throws -> String? {
        guard case let .managedSelf(sessionID) = self, !allows(target: target) else { return nil }
        let reference = target.lowercased()
        guard !reference.isEmpty, sessions().contains(where: {
            $0.workerDelegationID != nil && $0.id.lowercased().hasPrefix(reference)
        }) else { throw SessionControlRefusal.foreignTarget }
        return sessionID
    }
}

/// Who may see and answer an entry of the Mac inbox (`cockpit_inbox_decisions`, `cockpit_inbox_action`).
public extension SessionControlAuthority {
    /// An external agent and a tile for its own entries; and, as the registered lead of its project, a worker's
    /// answerable question there by text too (TC#76, user line 26.11.2026: what is not critical, lead or YOLO answer).
    /// The app decides again before the effect with its lead binding, the tile's open tool approval and
    /// `OrchestrationProtectedGround`; this check only lets the lead see and ask.
    func inboxAllows(_ entry: InboxDecisionEntry, sessions: @autoclosure () -> [SessionInsightEntry]) -> Bool {
        let target = (entry.sessionID ?? "").lowercased()
        if allows(target: target) {
            return true
        }
        guard case let .managedSelf(caller) = self, entry.kind == "question", entry.answerable, !target.isEmpty
        else { return false }
        let all = sessions()
        guard let own = all.first(where: { $0.id.lowercased() == caller }), own.projectLeadBindingID != nil,
              let tile = all.first(where: { $0.id.lowercased() == target }), tile.workerDelegationID != nil
        else { return false }
        return tile.projectID == own.projectID
    }

    /// What `cockpit_inbox_decisions` lists: what `inboxAllows`, except that a question YOLO holds for its
    /// owner's grace (`yoloHeld`, W10) rings for no external reader (Pling); its tile and the lead still see it.
    func inboxLists(_ entry: InboxDecisionEntry, sessions: @autoclosure () -> [SessionInsightEntry]) -> Bool {
        if case .externalOperator = self, entry.yoloHeld == true {
            return false
        }
        return inboxAllows(entry, sessions: sessions())
    }
}

/// Who may answer a Claude permission dialog (`cockpit_session_answer`, docs/qa/permission-dialog-answer.md).
/// The helper decides early; the app decides again right before the effect with its own lead bindings.
public extension SessionControlAuthority {
    /// A tile answers its own dialogs; another tile's only as the registered lead of that tile's project
    /// (the app then answers a permission dialog only). Workers and foreign leads get their own code.
    func dialogAnswerAllows(target: String, sessions: @autoclosure () -> [SessionInsightEntry]) throws {
        guard case let .managedSelf(caller) = self, !allows(target: target) else { return }
        let all = sessions(), reference = target.lowercased()
        guard let own = all.first(where: { $0.id.lowercased() == caller }), own.projectLeadBindingID != nil,
              let tile = all.first(where: { $0.id.lowercased() == reference }), tile.projectID == own.projectID
        else { throw SessionControlRefusal.permissionAnswerForbidden }
    }

    /// The orchestrator's own helper writes `origin: app`: its source ID, account and folder must be the
    /// published coordinator binding, and the coordinator process must be its ancestor with the same start.
    static func admitCoordinator(
        sourceID: String?, accountID: String?, workingDirectory: String?, snapshot: SessionInsightSnapshot?,
        fresh: ((SessionInsightSnapshot) -> Bool)? = nil,
        matches: (OrchestrationCoordinatorSourceBinding, String?) -> Bool = {
            ScheduleControlSource.matchesCoordinatorHelper($0, sourceID: $1)
        },
    ) throws -> ControlOrigin {
        guard let snapshot else { throw SessionControlRefusal.cockpitNotRunning }
        if let fresh {
            guard fresh(snapshot) else {
                if case let .aging(age) = snapshot.freshness() {
                    throw SessionControlRefusal.cockpitUnresponsive(pid: snapshot.appProcess, age: age)
                }
                throw SessionControlRefusal.cockpitNotRunning
            }
        } else {
            switch snapshot.freshness() {
            case .current: break
            case let .aging(age):
                throw SessionControlRefusal.cockpitUnresponsive(pid: snapshot.appProcess, age: age)
            case .appGone:
                throw SessionControlRefusal.cockpitNotRunning
            }
        }
        guard let sourceID, let binding = snapshot.coordinatorSource,
              binding.accountID.rawValue.uuidString.lowercased() == accountID?.lowercased(),
              workingDirectory.map({ $0 == binding.workingDirectory }) ?? true,
              matches(binding, sourceID)
        else { throw SessionControlRefusal.unboundCaller }
        return .app
    }
}

/// What `admit` let through: the same authority `resolve` decides, and the origin the request carries.
public struct ControlAdmission: Equatable, Sendable {
    public let authority: SessionControlAuthority
    public let origin: ControlOrigin
}

public extension SessionControlAuthority {
    /// The helper's check before a steering request is written; MCP tools and the CLI alike. It
    /// decides exactly like `resolve` and names the origin: an external agent (the CLI as
    /// `ControlOrigin.localCLIAgentID`) gets a proof bound to `binding`, a tile its own session.
    static func admit(
        _ binding: ControlBinding, externalAgentID: String?, hints: SessionInsightHints,
        snapshot: SessionInsightSnapshot?, controlToken explicitToken: String? = nil,
        capabilityDirectory: URL = SessionCapabilityProof.directory,
        environment: [String: String] = ProcessInfo.processInfo.environment,
    ) throws -> ControlAdmission {
        let authority = try resolve(
            externalAgentID: externalAgentID, hints: hints, snapshot: snapshot, controlToken: explicitToken,
            capabilityDirectory: capabilityDirectory, environment: environment,
        )
        switch authority {
        case let .externalOperator(agentID):
            // `resolve` admitted an external caller only with a token matching the published hash.
            guard let token = controlToken(explicit: explicitToken, environment: environment) else {
                throw SessionControlRefusal.controlTokenRequired
            }
            let proof = ControlProof.make(token: token, binding: binding)
            return .init(authority: authority, origin: .external(agentID: agentID, proof: proof))
        case let .managedSelf(sessionID):
            return .init(authority: authority, origin: .managed(sessionID: sessionID))
        }
    }

    /// The app's check right before a queued request takes effect, so revoking the setting or
    /// rotating the token stops what still waits. A legacy request never acts as the operator.
    /// Managed and app requests pass; their ownership stays with the consumer's existing checks.
    static func admit(
        queued request: some ControlledRequest, externalControlAllowed: Bool, controlToken: String?,
    ) throws {
        switch request.origin.canonical {
        case .legacy:
            throw SessionControlRefusal.originMissing
        case .managed, .app:
            return
        case let .external(_, proof):
            guard externalControlAllowed else { throw SessionControlRefusal.externalNotAllowed }
            guard let controlToken,
                  ControlProof.verify(proof, token: controlToken, binding: request.controlBinding) else {
                throw SessionControlRefusal.controlTokenRequired
            }
        }
    }
}

public enum SessionControlRefusal: LocalizedError, Equatable {
    public static let permissionAnswerForbiddenCode = "PERMISSION_ANSWER_FORBIDDEN"

    case cockpitNotRunning, cockpitUnresponsive(pid: Int32, age: TimeInterval), invalidAgent, managedCaller,
         externalNotAllowed, controlTokenRequired, unboundCaller, foreignTarget, forgedCapability,
         ambiguousOwner(String), originMissing, permissionAnswerForbidden
}
