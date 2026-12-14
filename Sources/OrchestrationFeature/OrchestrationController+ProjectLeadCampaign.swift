import CoreDomain
import Foundation

public enum ProjectLeadCampaignError: Error, Equatable, Sendable {
    case invalidProjects
    case conflictingRequest
    case unavailable
}

public extension OrchestrationController {
    func startProjectLeadCampaign(
        requestID: UUID, originalRequestText: String, task: String, projectIDs: [ProjectID],
    ) async throws -> ProjectLeadCampaign {
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard didLoad, !originalRequestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !trimmed.isEmpty, !projectIDs.isEmpty, Set(projectIDs).count == projectIDs.count else {
            throw ProjectLeadCampaignError.invalidProjects
        }
        if let existing = state.projectLeadCampaigns?.first(where: { $0.originalRequestID == requestID }) {
            guard existing.originalRequestText == originalRequestText, existing.task == trimmed,
                  existing.deliveries.map(\.projectID) == projectIDs else {
                throw ProjectLeadCampaignError.conflictingRequest
            }
            return existing
        }
        let campaign = ProjectLeadCampaign(
            originalRequestID: requestID, originalRequestText: originalRequestText,
            task: trimmed, projectIDs: projectIDs,
        )
        state.projectLeadCampaigns = (state.projectLeadCampaigns ?? []) + [campaign]
        do { try await persist() }
        catch {
            state.projectLeadCampaigns?.removeAll { $0.originalRequestID == requestID }
            throw error
        }
        return campaign
    }

    func updateProjectLeadCampaign(_ campaign: ProjectLeadCampaign) async throws {
        guard didLoad, let index = state.projectLeadCampaigns?.firstIndex(where: { $0.id == campaign.id }) else {
            throw ProjectLeadCampaignError.unavailable
        }
        state.projectLeadCampaigns?[index] = campaign
        try await persist()
    }
}
