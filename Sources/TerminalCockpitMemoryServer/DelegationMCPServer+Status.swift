import CockpitInboxFeature
import Foundation
import ProjectFeature
import SessionInsightFeature

extension DelegationMCPServer {
    func delegationStatus(_ arguments: [String: Any]) throws -> String {
        guard let id = nonEmpty(arguments["delegation_id"]) else { throw DelegationToolError.missing("delegation_id") }
        // Without an agent ID only a session's receipt is read; an external one stays bound to its agent.
        let agent = nonEmpty(arguments["external_agent_id"])
        guard let receipt = agent.map({ inbox.externalReceipt(id: id, agentID: $0) }) ?? inbox.sessionReceipt(id: id)
        else {
            throw DelegationToolError.notFound(id)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        var object = try JSONSerialization.jsonObject(with: encoder.encode(receipt)) as? [String: Any] ?? [:]
        // The receipt keeps the launch; the snapshot adds the tile's effective runtime after a switch.
        if let current = SessionInsightStore(inbox: inbox).read().flatMap({
            DelegationCurrentRuntime(receipt: receipt, entries: $0.sessions)
        }) {
            object["currentRuntime"] = try JSONSerialization.jsonObject(with: encoder.encode(current))
        }
        // What a waiting delegation waits for: each predecessor's own state, read now.
        let dependencies = inbox.dependencyStatuses(of: receipt)
        if !dependencies.isEmpty {
            object["dependencies"] = try JSONSerialization.jsonObject(with: encoder.encode(dependencies))
        }
        object.merge(waveStatusFields(for: receipt)) { current, _ in current }
        if let stalled = receipt.stallReason(launchHold: inbox.launchHoldState) {
            object["stalled"] = stalled
        }
        let data = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted],
        )
        return String(bytes: data, encoding: .utf8) ?? ""
    }

    func report(_ arguments: [String: Any]) throws -> String {
        try durableWorkerReport(arguments)
    }

    func strings(_ value: Any?) -> [String] {
        if let list = value as? [Any] {
            return list.compactMap { nonEmpty($0) }
        }
        return nonEmpty(value).map { text in
            text.split(whereSeparator: \.isNewline).map { String($0) }
        } ?? []
    }
}
