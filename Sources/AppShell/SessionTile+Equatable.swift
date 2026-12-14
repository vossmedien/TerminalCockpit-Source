import SwiftUI

// A status change of any session re-ran the grid body, which handed every tile new closures, so all
// 49 tile bodies re-ran with it (1699 trace). Tiles now compare their data; status, resize and
// contrast still arrive through the environment, the closures forward into the root.
// Ceiling: `goalControl.perform` keeps the goal snapshot it was built with while action and
// enablement stay equal; a changed objective then fails safely as "Das Ziel hat sich geändert".
extension SessionTile: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.session == rhs.session && lhs.runtime === rhs.runtime && lhs.sessionCatalog === rhs.sessionCatalog
                && lhs.usageState == rhs.usageState && lhs.projects == rhs.projects
                && lhs.viewportSize == rhs.viewportSize && lhs.isSelected == rhs.isSelected
                && sameData(lhs.sessionActions, rhs.sessionActions)
        }
    }

    private static func sameData(_ lhs: ProjectSessionActions, _ rhs: ProjectSessionActions) -> Bool {
        lhs.isDictating == rhs.isDictating && lhs.canDictate == rhs.canDictate
            && lhs.keyboardDiagnostics === rhs.keyboardDiagnostics
            && lhs.goalControl?.action == rhs.goalControl?.action
            && lhs.goalControl?.enabled == rhs.goalControl?.enabled
            && (lhs.refreshTerminal == nil) == (rhs.refreshTerminal == nil)
            && (lhs.scheduleAction == nil) == (rhs.scheduleAction == nil)
            && (lhs.reviewChanges == nil) == (rhs.reviewChanges == nil)
    }
}
