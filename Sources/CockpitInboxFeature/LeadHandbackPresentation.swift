import CoreDomain
import PersistenceAPI
import ProjectFeature

public extension LeadHandbackReceipt {
    /// Presentation can close before deployment; source deletion still requires `deliveryComplete`.
    func acceptsPresentation(of identity: OrchestrationSessionIdentity, revision: String) -> Bool {
        origin.matches(identity) && reportedOutcome == .success && sourceRevision == revision
            && decision?.outcome == .accepted && decision?.sourceRevision == revision
    }
}
