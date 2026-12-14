import CockpitInboxFeature
import Foundation
import ReleaseChannelFeature
import SessionInsightFeature

/// `cockpit_wait_for`: the helper checks the caller and the target once and writes the wait; the app
/// settles it and wakes the tile (`WaitConditionEvaluator`). Only a Cockpit session can wait, since
/// only a tile can be woken; an agent outside keeps reading its status tools.
extension DelegationMCPServer {
    func waitForResult(_ arguments: [String: Any]) throws -> [String: Any] {
        guard arguments["external_agent_id"] == nil else { throw DelegationToolError.invalid("external_agent_id") }
        guard let cwd = text(arguments["cwd"]), cwd.hasPrefix("/") else { throw DelegationToolError.missing("cwd") }
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() != .appGone else {
            return waitReply("COCKPIT_NOT_RUNNING", "Terminal Cockpit läuft nicht; nichts hinterlegt.", isError: true)
        }
        guard let caller = SessionInsightCaller.resolve(hints(arguments), in: snapshot.sessions), caller.mayWrite
        else {
            return waitReply(
                "SOURCE_UNAVAILABLE", "Das Cockpit ordnet dich keiner Session zu; nur Cockpit-Sessions können warten.",
                isError: true,
            )
        }
        try requireOwnFolder(cwd, sender: caller.entry, among: snapshot.sessions)
        if let cancel = text(arguments["cancel"]) {
            return try cancelWait(cancel, waiter: caller.entry)
        }
        return try registerWait(arguments, cwd: cwd, waiter: caller.entry, sessions: snapshot.sessions)
    }

    private func registerWait(
        _ arguments: [String: Any], cwd: String, waiter: SessionInsightEntry, sessions: [SessionInsightEntry],
    ) throws -> [String: Any] {
        guard let kind = text(arguments["kind"]).flatMap(WaitCondition.Kind.init(rawValue:)) else {
            throw DelegationToolError.missing("kind")
        }
        guard let target = text(arguments["target"]), target.count <= 200 else {
            throw DelegationToolError.missing("target")
        }
        let timeout = try waitTimeout(arguments)
        let requestID = try waitRequestID(arguments)
        if let requestID, let existing = inbox.waitConditions().first(where: {
            $0.requestID == requestID && $0.waiterSessionID == waiter.id.lowercased()
        }) {
            // A repeated call is the same wait; another target under the same key is a different intent.
            guard existing.kind == kind, (existing.requestedTarget ?? existing.target) == target else {
                throw DelegationToolError.invalid("request_id")
            }
            return existing.isOpen ? waitingReply(existing) : settledReply(existing)
        }
        guard inbox.openWaitConditions(waiter: waiter.id).count < WaitCondition.maximumOpenPerSession else {
            return waitReply(
                "TOO_MANY", "Du hast schon \(WaitCondition.maximumOpenPerSession) offene Wartebedingungen; "
                    + "beende eine mit cancel.", isError: true,
            )
        }
        switch waitAdmission(kind, target: target, waiter: waiter, sessions: sessions, cwd: cwd) {
        case .unknown:
            return waitReply(
                "UNKNOWN_TARGET", "\(kind.rawValue) „\(target)“ ist in deinem Projekt nicht bekannt; "
                    + "nichts hinterlegt. Ziel prüfen statt erneut warten.", isError: true,
            )
        case let .satisfiedNow(state):
            return waitReply("SATISFIED_NOW", "\(kind.rawValue) „\(target)“ ist schon \(state); keine Wartebedingung.")
        case let .wait(resolved, name):
            let condition = WaitCondition(
                requestID: requestID, kind: kind, target: resolved, requestedTarget: target, targetName: name,
                waiterSessionID: waiter.id, waiterProjectID: waiter.projectID, workingDirectory: cwd,
                createdAt: Date(), timeoutMinutes: timeout,
            )
            try inbox.save(condition)
            return waitingReply(condition)
        }
    }

    private func cancelWait(_ id: String, waiter: SessionInsightEntry) throws -> [String: Any] {
        guard let condition = inbox.waitCondition(id: id), condition.waiterSessionID == waiter.id.lowercased(),
              condition.isOpen else {
            return waitReply("NOT_FOUND", "Keine offene eigene Wartebedingung \(id).", isError: true)
        }
        try inbox.settleWaitCondition(id, outcome: .cancelled, observedState: nil, at: Date())
        return waitReply("CANCELLED", "Wartebedingung \(id) ist beendet; es kommt kein Weckruf.", waitID: id)
    }

    private enum WaitAdmission {
        case wait(String, name: String?)
        case satisfiedNow(String)
        case unknown
    }

    private func waitAdmission(
        _ kind: WaitCondition.Kind, target: String, waiter: SessionInsightEntry, sessions: [SessionInsightEntry],
        cwd: String,
    ) -> WaitAdmission {
        switch kind {
        case .delegation:
            guard let receipt = inbox.externalReceipt(id: target), Self.waitSees(receipt, waiter: waiter) else {
                return .unknown
            }
            return WaitCondition.delegationEndStates.contains(receipt.state)
                ? .satisfiedNow(receipt.state.rawValue) : .wait(receipt.id, name: nil)
        case .releaseCandidate:
            guard let fact = Self.waitReleaseFact(cwd) else { return .unknown }
            switch WaitCondition.releaseAdmission(label: target, fact: fact) {
            case .wait: return .wait(target, name: nil)
            case let .satisfiedNow(phase): return .satisfiedNow(phase)
            case .unknown: return .unknown
            }
        case .note:
            guard let sender = WaitCondition.noteSender(target, waiter: waiter, among: sessions)
            else { return .unknown }
            return .wait(sender.id.lowercased(), name: sender.name)
        }
    }

    /// A receipt of the waiter's project, or, before the app recorded a project, one the waiter sent or runs.
    static func waitSees(_ receipt: ExternalDelegationReceipt, waiter: SessionInsightEntry) -> Bool {
        if let project = receipt.projectID {
            return project.lowercased() == waiter.projectID.lowercased()
        }
        let own = waiter.id.lowercased()
        return receipt.requesterSessionID?.lowercased() == own || receipt.sessionID?.lowercased() == own
    }

    static func waitReleaseFact(_ cwd: String) -> WaitConditionReleaseFact? {
        guard let store = try? ReleaseChannelStore.locate(URL(fileURLWithPath: cwd, isDirectory: true)),
              store.exists, let state = try? store.read() else { return nil }
        return WaitConditionReleaseFact(
            label: state.candidate?.label, phase: state.candidate?.phase.rawValue, isOpen: state.hasOpenCandidate,
            nextCandidateNumber: state.nextCandidateNumber,
            ended: WaitConditionReleaseFact.endedLabels(state.history.map { ($0.kind, $0.detail) }),
        )
    }
}

private extension DelegationMCPServer {
    func waitTimeout(_ arguments: [String: Any]) throws -> Int {
        guard let number = arguments["timeout_minutes"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue), WaitCondition.isValidTimeout(number.intValue) else {
            throw DelegationToolError.invalid("timeout_minutes")
        }
        return number.intValue
    }

    func waitRequestID(_ arguments: [String: Any]) throws -> String? {
        guard let raw = arguments["request_id"] else { return nil }
        guard let text = raw as? String, let uuid = UUID(uuidString: text) else {
            throw DelegationToolError.invalid("request_id")
        }
        return uuid.uuidString.lowercased()
    }

    func waitingReply(_ condition: WaitCondition) -> [String: Any] {
        let deadline = ISO8601DateFormatter().string(from: condition.deadline)
        let subject = condition.kind == .note ? (condition.targetName ?? condition.target) : condition.target
        return waitReply(
            "WAITING", "Wartebedingung \(condition.id) (\(condition.kind.rawValue) \(subject)) gilt bis \(deadline). "
                + "Beende jetzt den Turn; das Cockpit weckt dich mit „\(WaitConditionWake.header) id=\(condition.id)“.",
            waitID: condition.id, deadline: deadline,
        )
    }

    func settledReply(_ condition: WaitCondition) -> [String: Any] {
        let outcome = condition.outcome?.rawValue ?? "settled"
        return waitReply(
            "SETTLED", "Wartebedingung \(condition.id) ist schon beendet (\(outcome)"
                + (condition.observedState.map { ", \($0)" } ?? "") + "); es kommt kein Weckruf mehr.",
            waitID: condition.id,
        )
    }

    func waitReply(
        _ code: String, _ message: String, isError: Bool = false, waitID: String? = nil, deadline: String? = nil,
    ) -> [String: Any] {
        var reply = MCPStdio.text(code + ": " + message, isError: isError)
        var structured: [String: Any] = ["status": code]
        structured["wait_id"] = waitID
        structured["deadline"] = deadline
        reply["structuredContent"] = structured
        return reply
    }
}
