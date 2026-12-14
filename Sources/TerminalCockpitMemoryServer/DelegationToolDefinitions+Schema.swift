import Foundation

extension DelegationToolDefinitions {
    static func schema(properties: [String: Any], required: [String]) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }

    static var sourceThreadProperty: [String: Any] {
        [
            "type": "string", "minLength": 1,
            "description": "Eigene native Thread-UUID. Externe Agenten nennen sie neben "
                + "external_agent_id als erklärte Identität ohne Bindung; "
                + "source_session_id und source_account_id gibt es für sie nicht.",
        ]
    }
}
