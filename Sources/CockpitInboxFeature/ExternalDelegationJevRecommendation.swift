import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

public extension ExternalDelegationReceipt {
    /// `applied` requires native model confirmation. A selected launch configuration awaiting that
    /// confirmation stays `observing` with its reason; `unavailable` means no recommendation was determined.
    struct JevRecommendation: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable {
            case applied, observing, unavailable
        }

        public var state: State
        public var decisionID: String?
        public var modelRequirement: String?
        public var contextDependency: String?
        public var reason: String?
        /// The task class the worker's model came from and who chose it (requester, jev, lead,
        /// none); missing in receipts written before task classes (ADR 0040).
        public var taskClass: String?
        public var taskClassSource: String?

        public init(
            state: State, decisionID: String? = nil, modelRequirement: String? = nil,
            contextDependency: String? = nil, reason: String? = nil, taskClass: String? = nil,
            taskClassSource: String? = nil,
        ) {
            self.state = state
            self.decisionID = decisionID
            self.modelRequirement = modelRequirement
            self.contextDependency = contextDependency
            self.reason = reason
            self.taskClass = taskClass
            self.taskClassSource = taskClassSource
        }
    }
}
