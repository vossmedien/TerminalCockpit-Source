import CockpitInboxFeature
import CoreFoundation
import Foundation
import ProjectFeature

extension DelegationMCPServer {
    func bulkGoalResume(_ arguments: [String: Any], statusOnly: Bool) throws -> [String: Any] {
        let id = try requiredMessageText(arguments, "request_id")
        let store = BulkGoalResumeInbox(inbox: inbox)
        let agent = arguments["external_agent_id"] as? String
        let cwd = try requiredMessageText(arguments, "cwd", trim: false)
        if statusOnly {
            let receipt = try store.status(id: id)
            guard agent != nil, receipt.request.externalAgentID == agent, receipt.request.cwd == cwd,
                  sessionID == nil else { throw SessionReopenInboxError.notFound }
            return try bulkGoalResumeResult(receipt, arguments: arguments)
        }
        guard case let .externalOperator(agentID) = try controlAuthority(arguments) else {
            throw SessionControlRefusal.foreignTarget
        }
        var preview = false
        if let value = arguments["preview"] {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw DelegationToolError.invalid("preview")
            }
            preview = number.boolValue
        }
        let request = try BulkGoalResumeRequest(
            id: id, externalAgentID: agentID, cwd: cwd, preview: preview,
        )
        return try bulkGoalResumeResult(store.submit(request), arguments: arguments)
    }

    private func bulkGoalResumeResult(
        _ receipt: BulkGoalResumeReceipt, arguments: [String: Any],
    ) throws -> [String: Any] {
        let offset = try bulkPageInteger(arguments, "offset", default: 0, range: 0 ... Int.max)
        let limit = try bulkPageInteger(arguments, "limit", default: 100, range: 1 ... 200)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(receipt)
        var structured = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let items = structured["items"] as? [[String: Any]] ?? []
        structured["items"] = Array(items.dropFirst(offset).prefix(limit))
        structured["total"] = items.count
        structured["offset"] = offset
        structured["next_offset"] = offset < items.count && items.count - offset > limit ? offset + limit : nil
        structured["counts"] = Dictionary(grouping: receipt.items, by: { $0.outcome.rawValue }).mapValues(\.count)
        let body = try JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys])
        guard let text = String(bytes: body, encoding: .utf8) else {
            throw DelegationToolError.invalid("receipt_encoding")
        }
        var result = MCPStdio.text(text, isError: receipt.phase == .unknown)
        result["structuredContent"] = structured
        return result
    }

    private func bulkPageInteger(
        _ arguments: [String: Any], _ key: String, default fallback: Int, range: ClosedRange<Int>,
    ) throws -> Int {
        guard let value = arguments[key] else { return fallback }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let integer = value as? Int, range.contains(integer) else {
            throw DelegationToolError.invalid(key)
        }
        return integer
    }
}

enum BulkGoalResumeToolDefinitions {
    static var tools: [[String: Any]] {
        [false, true].map { status in
            [
                "name": status ? "cockpit_bulk_goal_resume_status" : "cockpit_bulk_goal_resume",
                "description": status
                    ? "Reads a durable sweep, per-session outcomes and counts; offset/limit page frozen members. "
                    + "finished means all outcomes recorded, not universal success. unknown never replays."
                    : "One explicit cross-project sweep of ALL open native blocked (Goal stalled) and usageLimited "
                    + "goals, not quota-only. queued is admission; snapshotStartedAt marks membership capture. "
                    + "Active/complete/paused/no-goal, STOP, questions, drafts, pending input, ownership, reserve "
                    + "and drift remain protected and listed. Original identity retained. No background autoresume. "
                    + "Only an external operator under the existing user setting may request this global scope; "
                    + "bound Cockpit sessions retain self-only rights. Same UUID on retries. preview has no effects.",
                "inputSchema": DelegationToolDefinitions.schema(properties: [
                    "request_id": ["type": "string", "format": "uuid"],
                    "external_agent_id": RuntimeControlToolDefinitions.externalAgentProperty,
                    "cwd": ["type": "string"],
                    "preview": ["type": "boolean", "default": false],
                    "offset": ["type": "integer", "minimum": 0],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 200],
                ], required: ["request_id", "external_agent_id", "cwd"]),
            ]
        }
    }
}
