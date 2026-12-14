import Foundation

/// A dedicated project lead may be created from an explicit first user request or from the
/// Cockpit's bounded active-project monitor. Neither path is allowed to masquerade as the other.
enum ProjectLeadLaunchOrigin {
    static func allows(_ rawValue: String) -> Bool {
        rawValue == SessionInputSender.user.rawValue || rawValue == SessionInputSender.orchestrator.rawValue
    }
}
