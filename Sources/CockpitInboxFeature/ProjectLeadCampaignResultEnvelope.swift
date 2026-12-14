import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Strict payload sent through the already installed `cockpit_orchestrator_message` channel.
/// Its caller tuple is authenticated by that channel; this payload only binds it to a campaign.
public struct ProjectLeadCampaignResultEnvelope: Codable, Equatable, Sendable {
    public static let prefix = "[cockpit-project-lead-campaign-result/v1]\n"

    public let campaignRequestID: UUID
    public let deliveryID: UUID
    public let projectID: UUID
    public let campaignInstructionIntentID: String
    public let resultInstructionIntentID: String
    public let outcome: DelegationOutcome
    public let summary: String
    public let path: String
    public let nextStep: String

    public init(
        campaignRequestID: UUID, deliveryID: UUID, projectID: UUID, campaignInstructionIntentID: String,
        resultInstructionIntentID: String, outcome: DelegationOutcome, summary: String, path: String,
        nextStep: String,
    ) {
        self.campaignRequestID = campaignRequestID
        self.deliveryID = deliveryID
        self.projectID = projectID
        self.campaignInstructionIntentID = campaignInstructionIntentID
        self.resultInstructionIntentID = resultInstructionIntentID
        self.outcome = outcome
        self.summary = summary
        self.path = path
        self.nextStep = nextStep
    }

    public static func isResultMessage(_ message: String) -> Bool {
        message.hasPrefix(prefix)
    }

    public static func decode(_ request: OrchestratorMessageRequest) throws -> Self? {
        try decodeFinalText(request.message)
    }

    /// A native result is authority only when its complete final answer is exactly this envelope.
    /// Markdown fences, commentary and a matching prefix embedded in prose are deliberately rejected.
    public static func decodeFinalText(_ text: String) throws -> Self? {
        guard isResultMessage(text) else { return nil }
        let payload = String(text.dropFirst(prefix.count))
        return try JSONDecoder().decode(Self.self, from: Data(payload.utf8))
    }
}
