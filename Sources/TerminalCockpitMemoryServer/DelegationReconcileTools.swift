import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import SessionInsightFeature

extension DelegationMCPServer {
    func delegationReconcile(_ arguments: [String: Any]) throws -> [String: Any] {
        let allowed = Set([
            "request_id",
            "original_delegation_id",
            "source_session_id",
            "source_thread_id",
            "external_agent_id",
            "cwd",
            "purpose",
            "legacy_report",
        ])
        guard arguments.keys.allSatisfy(allowed.contains) else { throw DelegationToolError.invalid("arguments") }
        let purpose = try reconcilePurpose(arguments)
        let legacy = try legacyReportExpectation(arguments, purpose: purpose)
        let caller = try purpose == .acceptedLegacyReport
            ? legacyReportOperator(arguments) : delegationReconcileCaller(arguments)
        let request = try DelegationLaunchReconciliationRequest(
            id: requiredMessageText(arguments, "request_id"),
            originalDelegationID: requiredMessageText(arguments, "original_delegation_id"), caller: caller,
            externalAgentID: arguments["external_agent_id"] as? String,
            purpose: purpose, legacyReport: legacy,
        )
        let store = DelegationLaunchReconciliationInbox(inbox: inbox)
        let receipt = try store.submit(request)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
        let data = try encoder.encode(receipt)
        var result = MCPStdio.text(
            String(bytes: data, encoding: .utf8) ?? "", isError: receipt.phase == .refused,
        )
        result["structuredContent"] = try JSONSerialization.jsonObject(with: data)
        return result
    }

    private func reconcilePurpose(_ arguments: [String: Any]) throws -> DelegationLaunchReconciliationRequest.Purpose? {
        guard let value = arguments["purpose"] else { return nil }
        guard let raw = value as? String, let purpose = DelegationLaunchReconciliationRequest.Purpose(rawValue: raw)
        else { throw DelegationToolError.invalid("purpose") }
        return purpose
    }

    private func legacyReportExpectation(
        _ arguments: [String: Any], purpose: DelegationLaunchReconciliationRequest.Purpose?,
    ) throws -> LegacyReportRecoveryExpectation? {
        guard purpose == .acceptedLegacyReport else {
            guard arguments["legacy_report"] == nil else { throw DelegationToolError.invalid("legacy_report") }
            return nil
        }
        guard let object = arguments["legacy_report"] as? [String: Any],
              Set(object.keys) == Set(DelegationReconcileToolDefinitions.legacyProperties.keys)
        else { throw DelegationToolError.invalid("legacy_report") }
        let result = try JSONDecoder().decode(
            LegacyReportRecoveryExpectation.self, from: JSONSerialization.data(withJSONObject: object),
        )
        try result.validate()
        return result
    }

    private func legacyReportOperator(_ arguments: [String: Any]) throws -> OrchestratorMessageCaller {
        guard arguments["source_session_id"] == nil,
              let agent = arguments["external_agent_id"] as? String,
              case let .externalOperator(authorizedAgent) = try controlAuthority(arguments), authorizedAgent == agent
        else { throw DelegationToolError.invalid("legacy_operator") }
        return try .init(
            accountID: accountID ?? "", sessionID: OrchestratorMessageCaller.externalPrefix + agent,
            threadID: requiredMessageText(arguments, "source_thread_id"),
            cwd: requiredMessageText(arguments, "cwd", trim: false),
        )
    }

    private func delegationReconcileCaller(_ arguments: [String: Any]) throws -> OrchestratorMessageCaller {
        if let agent = arguments["external_agent_id"] as? String {
            guard arguments["source_session_id"] == nil,
                  case .externalOperator = try controlAuthority(arguments) else {
                throw DelegationToolError.invalid("original_caller")
            }
            return try .init(
                accountID: accountID ?? "", sessionID: OrchestratorMessageCaller.externalPrefix + agent,
                threadID: "", cwd: requiredMessageText(arguments, "cwd", trim: false),
            )
        }
        guard arguments["external_agent_id"] == nil,
              let source = arguments["source_session_id"] as? String, UUID(uuidString: source) != nil else {
            throw DelegationToolError.invalid("source_session_id")
        }
        let caller = try storedOrchestratorCaller(arguments)
        // A shared account or caller-named folder alone must never impersonate the original parent.
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .current,
              let native = SessionInsightCaller.resolve(hints(arguments), in: snapshot.sessions),
              native.matchesNativeSource(caller) else { throw DelegationLaunchReconciliationError.sourceUnavailable }
        return caller
    }
}

enum DelegationReconcileToolDefinitions {
    static var tool: [String: Any] {
        [
            "name": "cockpit_delegate_reconcile",
            "description": "Gleicht ausschließlich einen vorhandenen Worker-LAUNCH unknown ab. "
                + "Neue request_id bezeichnet nur diesen Abgleich; original_delegation_id und exakter "
                + "Originalcaller bleiben erhalten. Gleiche request_id liest dieselbe Quittung. "
                + "queued ist nur Aufnahme; bound belegt nur die vorhandene Laufzeitbindung. "
                + "Kein Workerstart, Erstbrief, Input-/Nachrichtenreplay oder Goalauftrag. "
                + "Ohne vollständigen Originalruntimebeleg bleibt der alte Start ungeklärt. "
                + "Der ausdrückliche purpose accepted_legacy_report ist separat: nur ein tatsächlicher externer "
                + "Operator darf die belegte alte Reportannahme im vorhandenen Receipt wiederherstellen. "
                + "Kein Reportreplay, kein Goal-/Launchstatusschluss; reportRecovered ist nur Herkunftsübernahme.",
            "inputSchema": schema,
        ]
    }

    private static var schema: [String: Any] {
        var result = DelegationToolDefinitions.schema(properties: [
            "request_id": ["type": "string", "format": "uuid"],
            "original_delegation_id": ["type": "string", "pattern": "^[0-9a-f]{8}$"],
            "source_session_id": ["type": "string", "format": "uuid"],
            "source_thread_id": ["type": "string", "minLength": 1],
            "external_agent_id": RuntimeControlToolDefinitions.externalAgentProperty,
            "cwd": ["type": "string", "description": "Originalcaller-CWD; bei Legacy-Recovery heutiger Operator-CWD"],
            "purpose": ["type": "string", "enum": ["accepted_legacy_report"]],
            "legacy_report": [
                "type": "object", "properties": legacyProperties,
                "required": legacyProperties.keys.sorted(), "additionalProperties": false,
            ],
        ], required: ["request_id", "original_delegation_id", "cwd"])
        result["oneOf"] = [["required": ["source_session_id", "source_thread_id"]], ["required": ["external_agent_id"]]]
        return result
    }

    static var legacyProperties: [String: Any] {
        var result: [String: Any] = [:]
        for name in ["launchReceiptID", "callRecordID", "resultRecordID", "goalRecordID"] {
            result[name] = ["type": "string", "format": "uuid"]
        }
        for name in ["delegationDigest", "transcriptDigest"] {
            result[name] = ["type": "string", "pattern": "^[0-9a-f]{64}$"]
        }
        result["launchRevision"] = ["type": "integer", "minimum": 0]
        result["transcriptPath"] = ["type": "string", "maxLength": 4096]
        result["toolUseID"] = ["type": "string", "minLength": 1, "maxLength": 256]
        return result
    }
}
