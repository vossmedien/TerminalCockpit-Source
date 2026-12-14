import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import SessionInsightFeature

extension DelegationMCPServer {
    var schedulingInstructions: String {
        SchedulingToolDefinitions.instructions
    }

    var schedulingToolCatalog: [[String: Any]] {
        SchedulingToolDefinitions.tools(coordinatorSourceID: coordinatorSourceID)
    }

    func schedulingResult(_ name: String, arguments: [String: Any]) throws -> [String: Any] {
        guard let version = arguments["api_version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(), version == 1 else { throw ScheduleControlError.invalid }
        let id = try requiredMessageText(arguments, "request_id")
        let store = ScheduleControlInbox(inbox: inbox)
        if name == "cockpit_schedule_receipt" {
            return try storedSchedulingReceipt(id, arguments: arguments, store: store)
        }
        let caller = try schedulingSource(arguments)
        let operation = String(name.dropFirst("cockpit_schedule_".count))
        var payload = arguments
        for key in [
            "api_version",
            "request_id",
            "source_session_id",
            "coordinator_source_id",
            "source_thread_id",
            "cwd",
            "external_agent_id",
            "control_token",
        ] {
            payload.removeValue(forKey: key)
        }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        let build = { (origin: ControlOrigin) in
            try ScheduleControlRequest(
                apiVersion: 1, id: id, caller: caller, operation: operation,
                payloadJSON: String(bytes: data, encoding: .utf8) ?? "", origin: origin,
            )
        }
        // An external caller's request carries the origin the steering tools' one check gives it.
        let request = try caller.externalAgentID == nil ? build(.legacy) : admitted(arguments, build: build).request
        do {
            let existing = try store.status(id: id, caller: caller)
            guard existing.request == request else { throw ScheduleControlError.conflict }
            return try schedulingReceipt(existing)
        } catch ScheduleControlError.notFound {}
        guard store.hasCurrentConsumer(), let snapshot = SessionInsightStore(inbox: inbox).read(),
              snapshot.freshness() == .current,
              try schedulingSource(arguments, current: true) == caller else { throw ScheduleControlError.unavailable }
        return try schedulingReceipt(store.submit(request))
    }

    private func schedulingSource(_ arguments: [String: Any], current: Bool = false) throws -> ScheduleControlSource {
        if arguments["external_agent_id"] != nil {
            return try externalSchedulingSource(arguments)
        }
        let snapshot = SessionInsightStore(inbox: inbox).read()
        if current, snapshot?.freshness() != .current {
            throw ScheduleControlError.unavailable
        }
        if coordinatorSourceID != nil {
            guard let access = snapshot?.coordinatorSchedulingAccess else { throw ScheduleControlError.unavailable }
            return try .coordinator(schedulingCoordinatorBinding(arguments, snapshot: snapshot), chat: access)
        }
        return try schedulingSessionSource(arguments, snapshot: snapshot, current: current)
    }

    /// An external agent schedules as the operator only under the steering tools' own check: a fresh
    /// snapshot, "Externe Agenten dürfen Sessions steuern" and the control token (`controlAuthority`).
    /// It names its native thread; session and coordinator fields belong to other sources.
    private func externalSchedulingSource(_ arguments: [String: Any]) throws -> ScheduleControlSource {
        guard let agent = arguments["external_agent_id"] as? String else { throw SessionControlRefusal.invalidAgent }
        guard arguments["source_session_id"] == nil, arguments["coordinator_source_id"] == nil,
              let thread = text(arguments["source_thread_id"]) else { throw ScheduleControlError.invalid }
        guard case .externalOperator = try controlAuthority(arguments) else { throw ScheduleControlError.denied }
        return .external(agentID: agent, threadID: thread)
    }

    private func schedulingCoordinatorBinding(_ arguments: [String: Any], snapshot: SessionInsightSnapshot? = nil)
        throws -> OrchestrationCoordinatorSourceBinding {
        guard let coordinatorSourceID, arguments["source_session_id"] == nil,
              arguments["external_agent_id"] == nil,
              let binding = (snapshot ?? SessionInsightStore(inbox: inbox).read())?.coordinatorSource,
              arguments["coordinator_source_id"] as? String == coordinatorSourceID,
              binding.accountID.rawValue.uuidString.lowercased() == accountID?.lowercased(),
              arguments["source_thread_id"].map({ $0 as? String == binding.threadID }) ?? true,
              arguments["cwd"].map({ $0 as? String == binding.workingDirectory }) ?? true,
              ScheduleControlSource.matchesCoordinatorHelper(binding, sourceID: coordinatorSourceID)
        else { throw ScheduleControlError.denied }
        return binding
    }

    private func storedSchedulingReceipt(_ id: String, arguments: [String: Any], store: ScheduleControlInbox) throws
        -> [String: Any] {
        if coordinatorSourceID != nil {
            return try schedulingReceipt(store.status(id: id, coordinator: schedulingCoordinatorBinding(arguments)))
        }
        return try schedulingReceipt(store.status(id: id, caller: schedulingSource(arguments)))
    }

    private func schedulingSessionSource(
        _ arguments: [String: Any], snapshot: SessionInsightSnapshot?, current: Bool,
    ) throws -> ScheduleControlSource {
        guard arguments["coordinator_source_id"] == nil else { throw ScheduleControlError.denied }
        let caller = try storedOrchestratorCaller(arguments)
        guard caller.isManaged else { throw ScheduleControlError.denied }
        if let sessionID {
            guard sessionID.lowercased() == caller.sessionID else { throw ScheduleControlError.denied }
        } else {
            guard let snapshot,
                  let source = SessionInsightCaller.resolve(hints(arguments), in: snapshot.sessions),
                  source.matchesNativeSource(caller) else { throw ScheduleControlError.denied }
        }
        // New admissions below additionally require a fresh snapshot and an exact native entry.
        if current, let snapshot {
            guard let source = SessionInsightCaller.resolve(hints(arguments), in: snapshot.sessions),
                  source.matchesNativeSource(caller) else { throw ScheduleControlError.denied }
        }
        return .session(caller)
    }

    private func schedulingReceipt(_ receipt: ScheduleControlReceipt) throws -> [String: Any] {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(receipt)
        var result = MCPStdio.text(
            String(bytes: data, encoding: .utf8) ?? "",
            isError: [.refused, .unknown].contains(receipt.phase),
        )
        result["structuredContent"] = try JSONSerialization.jsonObject(with: data)
        return result
    }
}
