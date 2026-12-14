import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// A project lead's one durable result for an ordered cockpit campaign. The app verifies every
/// binding field against persisted campaign and native-instruction receipts before it can advance.
public struct ProjectLeadCampaignResult: Codable, Equatable, Sendable {
    public let campaignRequestID: UUID
    public let deliveryID: UUID
    public let projectID: ProjectID
    public let sourceSessionID: SessionID
    public let sourceAccountID: AccountID
    public let sourceThreadID: String
    public let campaignInstructionIntentID: String
    public let resultInstructionIntentID: String
    public let outcome: DelegationOutcome
    public let summary: String
    public let path: String
    public let nextStep: String
    public let createdAt: Date

    public init(
        campaignRequestID: UUID, deliveryID: UUID, projectID: ProjectID, sourceSessionID: SessionID,
        sourceAccountID: AccountID, sourceThreadID: String, campaignInstructionIntentID: String,
        resultInstructionIntentID: String, outcome: DelegationOutcome, summary: String, path: String,
        nextStep: String, createdAt: Date = Date(),
    ) {
        self.campaignRequestID = campaignRequestID
        self.deliveryID = deliveryID
        self.projectID = projectID
        self.sourceSessionID = sourceSessionID
        self.sourceAccountID = sourceAccountID
        self.sourceThreadID = sourceThreadID
        self.campaignInstructionIntentID = campaignInstructionIntentID
        self.resultInstructionIntentID = resultInstructionIntentID
        self.outcome = outcome
        self.summary = summary
        self.path = path
        self.nextStep = nextStep
        self.createdAt = createdAt
    }
}

/// Immutable on-disk campaign result. It remains until the campaign state has durably consumed it.
public struct PendingProjectLeadCampaignResult: Sendable, Identifiable {
    public let id: String
    public let result: ProjectLeadCampaignResult
    public let data: Data
    fileprivate let directory: URL

    init(id: String, result: ProjectLeadCampaignResult, data: Data, directory: URL) {
        self.id = id
        self.result = result
        self.data = data
        self.directory = directory.standardizedFileURL.resolvingSymlinksInPath()
    }
}

public extension DelegationInbox {
    /// One delivery has one immutable result file. Retries with the same payload reuse it;
    /// a conflicting second outcome is rejected before it can create a second pending receipt.
    func submit(_ result: ProjectLeadCampaignResult) throws {
        let name = "campaign-lead-result-\(result.deliveryID.uuidString).json"
        let target = directory.appending(path: name)
        if FileManager.default.fileExists(atPath: target.path) {
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            guard let existing = try? decoder.decode(ProjectLeadCampaignResult.self, from: Data(contentsOf: target)),
                  Self.sameCampaignPayload(existing, result) else {
                throw OrchestratorMessageError.conflict
            }
            return
        }
        try write(result, name: name)
    }

    private static func sameCampaignPayload(
        _ lhs: ProjectLeadCampaignResult,
        _ rhs: ProjectLeadCampaignResult,
    ) -> Bool {
        lhs.campaignRequestID == rhs.campaignRequestID && lhs.deliveryID == rhs.deliveryID
            && lhs.projectID == rhs.projectID && lhs.sourceSessionID == rhs.sourceSessionID
            && lhs.sourceAccountID == rhs.sourceAccountID && lhs.sourceThreadID == rhs.sourceThreadID
            && lhs.campaignInstructionIntentID == rhs.campaignInstructionIntentID
            && lhs.resultInstructionIntentID == rhs.resultInstructionIntentID && lhs.outcome == rhs.outcome
            && lhs.summary == rhs.summary && lhs.path == rhs.path && lhs.nextStep == rhs.nextStep
    }

    func pendingProjectLeadCampaignResults() -> [PendingProjectLeadCampaignResult] {
        let names = (try? InboxListingCache.shared.names(in: directory)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return names.compactMap { name -> PendingProjectLeadCampaignResult? in
            guard name.hasPrefix("campaign-lead-result-"), name.hasSuffix(".json"),
                  let url = try? campaignResultURL(name), let data = try? Data(contentsOf: url),
                  let result = try? decoder.decode(ProjectLeadCampaignResult.self, from: data) else { return nil }
            return .init(id: name, result: result, data: data, directory: directory)
        }.sorted {
            $0.result.createdAt == $1.result.createdAt ? $0.id < $1.id : $0.result.createdAt < $1.result.createdAt
        }
    }

    func acknowledgeProjectLeadCampaignResult(_ pending: PendingProjectLeadCampaignResult) throws {
        guard directory.standardizedFileURL.resolvingSymlinksInPath() == pending.directory else {
            throw PendingDelegationReport.Failure.differentInbox
        }
        let url = try campaignResultURL(pending.id)
        guard try Data(contentsOf: url) == pending.data else { throw PendingDelegationReport.Failure.changed }
        try FileManager.default.removeItem(at: url)
    }

    private func campaignResultURL(_ name: String) throws -> URL {
        guard name.hasPrefix("campaign-lead-result-"), name.hasSuffix(".json"), name.utf8.count <= 255,
              !name.contains("/"), !name.contains("\0") else { throw PendingDelegationReport.Failure.invalidFile }
        let url = directory.appendingPathComponent(name, isDirectory: false)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw PendingDelegationReport.Failure.invalidFile
        }
        return url
    }
}
