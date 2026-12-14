import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension DelegationMCPServer {
    /// An earlier delegation this one carries on (`DelegationLine`); only a well-formed ID is passed on.
    func continues(_ arguments: [String: Any]) throws -> String? {
        let id = (arguments["continues"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !id.isEmpty else { return nil }
        guard ExternalDelegationReceipt.isValidID(id) else { throw DelegationToolError.invalid("continues") }
        return id
    }

    func agentMode(_ arguments: [String: Any]) throws -> NativeAgentMode? {
        guard let raw = arguments["agent_mode"] else { return nil }
        guard let value = nonEmpty(raw), let mode = NativeAgentMode(rawValue: value.lowercased()) else {
            throw DelegationToolError.invalid("agent_mode")
        }
        return mode
    }

    func delegationRequestBase(
        _ arguments: [String: Any], task: String, contract: DelegationContract,
        mode: NativeAgentMode?, agent: String?,
    ) throws -> DelegationRequest {
        let provider = nonEmpty(arguments["provider"]).map { $0.lowercased() }
        let source = try nativeSource(arguments, externalAgent: agent)
        var request = DelegationRequest(
            task: task, provider: provider == "auto" ? nil : provider, reason: nonEmpty(arguments["reason"]),
            workingDirectory: nonEmpty(arguments["cwd"]) ?? FileManager.default.currentDirectoryPath,
            processAncestors: ProcessAncestry.ancestors(), sessionID: source.sessionID,
        )
        request.accountID = source.accountID
        request.sourceThreadID = source.threadID
        request.sourceBindingIsExplicit = source.isExplicit ? true : nil
        request.contract = contract
        request.goal = nonEmpty(arguments["goal"])
        request.account = try unrefusedAccount(nonEmpty(arguments["account"]), provider: request.provider)
        request.model = nonEmpty(arguments["model"])
        request.reasoning = nonEmpty(arguments["reasoning_effort"]).map { $0.lowercased() }
        request.modelReason = nonEmpty(arguments["model_reason"])
        request.planFirst = mode == .plan ? true : arguments["plan_first"] as? Bool
        request.agentMode = mode
        return request
    }
}
