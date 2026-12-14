import AutomationDomain
import CockpitInboxFeature
import Foundation
import ProjectFeature
import ReleaseChannelFeature
import SchedulingFeature

extension CockpitScheduleControlAdapter {
    func execute(_ request: ScheduleControlRequest) async throws -> String {
        let body = try requestBody(request)
        guard let authorization else { throw ScheduleControlError.invalid }
        if request.operation == "list" {
            return try await list(request, body: body, authorization: authorization)
        }
        if request.operation == "create" {
            let definition = try definition(body)
            let action = try definition.action(requestID: uuid(request.id))
            let fence = try await authorization(request, action, true)
            attemptedEffect = true
            let saved = try await controller.createAgentSchedule(
                definition,
                requestID: uuid(request.id),
                authorize: { _ in try fence() },
            )
            return try await output(saved)
        }
        let id = try uuid(body["schedule_id"] as? String)
        guard let original = try await persistence.schedule(id: id) else { throw ScheduleControlError.denied }
        let mutating = request.operation != "get"
        let fence = try await authorization(request, original, mutating)
        try fence()
        if !mutating {
            return try await output(original)
        }
        guard let revision = body["expected_revision"] as? NSNumber,
              CFGetTypeID(revision) != CFBooleanGetTypeID(), revision.intValue >= 0,
              revision.doubleValue == Double(revision.intValue), original.revision == revision.intValue,
              try uuid(body["authority_id"] as? String) == original.authority.requestID
        else { throw ScheduleControlError.conflict }
        return try await mutate(request, body: body, original: original, fence: fence, authorization: authorization)
    }

    private func requestBody(_ request: ScheduleControlRequest) throws -> [String: Any] {
        guard let body = try JSONSerialization.jsonObject(with: Data(request.payloadJSON.utf8)) as? [String: Any]
        else { throw ScheduleControlError.invalid }
        let fields: [String: Set<String>] = [
            "list": ["limit", "offset", "include_archived", "target_session_id"],
            "get": ["schedule_id"], "create": ["definition"],
            "update": ["schedule_id", "expected_revision", "authority_id", "definition"],
            "enable": ["schedule_id", "expected_revision", "authority_id"],
            "disable": ["schedule_id", "expected_revision", "authority_id"],
            "cancel": ["schedule_id", "expected_revision", "authority_id"],
            "run_once": ["schedule_id", "expected_revision", "authority_id"],
        ]
        guard let allowed = fields[request.operation], Set(body.keys).isSubset(of: allowed) else {
            throw ScheduleControlError.invalid
        }
        return body
    }

    private func mutate(
        _ request: ScheduleControlRequest,
        body: [String: Any],
        original: ScheduledAction,
        fence: @escaping @Sendable () throws -> Void,
        authorization: Authorization,
    ) async throws -> String {
        let id = original.id, revision = original.revision, authority = original.authority.requestID
        if request.operation == "run_once" {
            attemptedEffect = true
            let run = try await controller.runAgentScheduleOnce(
                id: id, expectedRevision: revision, authorityID: authority, requestID: uuid(request.id),
                authorize: { _ in try fence() },
            )
            return try await output(persistence.schedule(id: id) ?? original, manualRun: run.id)
        }
        let saved: ScheduledAction
        if request.operation == "update" {
            let definition = try definition(body)
            let changed = try definition.action(requestID: uuid(request.id), replacing: original)
            let changedFence = try await authorization(request, changed, true)
            attemptedEffect = true
            saved = try await controller.updateAgentSchedule(
                id: id, expectedRevision: revision, authorityID: authority, definition: definition,
                requestID: uuid(request.id), authorize: { _ in try fence(); try changedFence() },
            )
        } else {
            let statuses: [String: ScheduledAction.Status] = [
                "enable": .active,
                "disable": .paused,
                "cancel": .archived,
            ]
            guard let status = statuses[request.operation] else { throw ScheduleControlError.invalid }
            attemptedEffect = true
            saved = try await controller.setAgentScheduleStatus(
                status,
                id: id,
                expectedRevision: revision,
                authorityID: authority,
                authorize: { _ in try fence() },
            )
        }
        return try await output(saved)
    }

    private func list(_ request: ScheduleControlRequest, body: [String: Any], authorization: Authorization) async throws
        -> String {
        let limit = body["limit"] as? Int ?? 50, offset = body["offset"] as? Int ?? 0
        guard (1 ... 200).contains(limit), offset >= 0 else { throw ScheduleControlError.invalid }
        let actions = try await persistence.schedules(
            includeArchived: body["include_archived"] as? Bool ?? false,
            limit: limit,
            offset: offset,
        )
        var snapshots = [[String: Any]]()
        for action in actions {
            do {
                let fence = try await authorization(request, action, false)
                try fence()
                try await snapshots.append(snapshot(action))
            } catch ScheduleControlError.denied { continue }
        }
        var result: [String: Any] = ["api_version": 1, "schedules": snapshots]
        result["target_context"] = try await targetContext(request, body: body)
        result["next_offset"] = actions.count == limit ? offset + actions.count : nil
        return try json(result)
    }

    private func output(_ action: ScheduledAction, manualRun: String? = nil) async throws -> String {
        var result: [String: Any] = try await ["api_version": 1, "schedule": snapshot(action)]
        result["manual_run_id"] = manualRun
        return try json(result)
    }

    private func snapshot(_ action: ScheduledAction) async throws -> [String: Any] {
        let runs = try await persistence.scheduledRuns(scheduleID: action.id, unfinishedOnly: false, limit: 200)
        let value = CockpitCompanionSchedules.snapshot(action, runs: runs, bindings: [:], observedAt: Date())
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        var result = try JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any] ?? [:]
        result["authority_id"] = action.authority.requestID.uuidString
        result["starts_at"] = ISO8601DateFormatter().string(from: action.startsAt)
        result["ends_at"] = action.endsAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull()
        result["maximum_runs"] = action.maximumRuns as Any? ?? NSNull()
        result["claimed_run_count"] = action.claimedRunCount
        result["stop_when_verified"] = action.stopWhenVerified
        result["missed_policy"] = action.missedPolicy.rawValue
        result["delivery_window_seconds"] = action.deliveryWindowSeconds
        result["execution"] = try JSONSerialization.jsonObject(with: encoder.encode(action.execution))
        result["session_context"] = try action.sessionContext.map {
            try JSONSerialization.jsonObject(with: encoder.encode($0))
        }
        return result
    }

    private func definition(_ body: [String: Any]) throws -> SchedulingAgentDefinition {
        guard let value = body["definition"] as? [String: Any] else { throw ScheduleControlError.invalid }
        return try .decode(JSONSerialization.data(withJSONObject: value))
    }

    private func uuid(_ value: String?) throws -> UUID {
        guard let value, let result = UUID(uuidString: value) else { throw ScheduleControlError.invalid }
        return result
    }

    private func json(_ value: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        guard let result = String(bytes: data, encoding: .utf8) else { throw ScheduleControlError.invalid }
        return result
    }
}
