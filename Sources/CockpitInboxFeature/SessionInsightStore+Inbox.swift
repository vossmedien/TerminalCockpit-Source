import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

public extension SessionInsightStore {
    /// "…/Terminal Cockpit/Session Insight/sessions.json" for the standard inbox.
    init(inbox: DelegationInbox) {
        self.init(
            file: inbox.directory.deletingLastPathComponent()
                .appending(path: "Session Insight/sessions.json", directoryHint: .notDirectory),
        )
    }
}
