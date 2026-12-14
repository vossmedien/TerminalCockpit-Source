import CockpitInboxFeature
import SwiftUI

// The root re-evaluates about twice a second (loop ticks publish observed state). Its closures
// made every evaluation a new `WorkspaceOverview`, so the whole grid re-ran its body and every tile
// got new inputs: with 49 tiles each tick cost a full grid diff and layout (1697 Animation Hitches
// trace: 192 ms of hitches per second, a 300–600 ms stall every 5 s). Only the data decides now.
// The closures forward into the root, whose state lives in shared `@State`/controller storage.
// Time-based states (90-s goal observation expiry) refresh with `refreshEpoch` within 30 s.
// Ceiling: `projectLeadHeader` is an opaque view; a project page with a lead header always redraws.
extension WorkspaceOverview: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.destination == rhs.destination && lhs.projectName == rhs.projectName
                && lhs.sessions == rhs.sessions && lhs.statusSessions == rhs.statusSessions
                && lhs.statuses == rhs.statuses && lhs.activityFilter == rhs.activityFilter
                && lhs.backgroundSessions == rhs.backgroundSessions && lhs.emptyState == rhs.emptyState
                && lhs.runtimeStore === rhs.runtimeStore && lhs.sessionCatalog === rhs.sessionCatalog
                && lhs.usageController === rhs.usageController && lhs.projects == rhs.projects
                && lhs.tileLayouts == rhs.tileLayouts && lhs.selectedSessionID == rhs.selectedSessionID
                && lhs.prefersSingleRowForThree == rhs.prefersSingleRowForThree && lhs.goalRevision == rhs.goalRevision
                && lhs.refreshEpoch == rhs.refreshEpoch
                && (lhs.arrange == nil) == (rhs.arrange == nil)
                && lhs.newSession?.lastSettings == rhs.newSession?.lastSettings
                && (lhs.newSession == nil) == (rhs.newSession == nil)
                && (lhs.projectLeadHeader == nil) == (rhs.projectLeadHeader == nil)
        }
    }
}
