import AutomationDomain
import Foundation

extension SchedulingController {
    /// CAS still decides the write. This read only prevents carrying an old grant into new work.
    func renewingChangedWorkAuthority(
        _ input: ScheduledAction, expectedRevision: Int?, requestID: UUID? = nil,
    ) async throws -> ScheduledAction {
        guard let expectedRevision, let original = try await persistence.schedule(id: input.id),
              original.revision == expectedRevision else { return input }
        guard !input.hasSameAuthorizedWork(as: original), input.authority.requestID == original.authority.requestID
        else { return input }
        let replacement = requestID ?? UUID()
        guard replacement != original.authority.requestID else { throw AutomationStoreError.identityConflict }
        return input.reauthorizing(requestID: replacement)
    }
}
