import CoreDomain
import Foundation
import ProjectFeature

extension ClaudeActivityMonitor {
    /// Keep the last successful read fresh without redrawing every monitor event.
    nonisolated static func shouldPublishWork(
        _ latest: [SessionID: SessionBackgroundWork], after previous: [SessionID: SessionBackgroundWork],
    ) -> Bool {
        if latest.mapValues(\.items) != previous.mapValues(\.items) {
            return true
        }
        return latest.contains { sessionID, snapshot in
            guard let old = previous[sessionID] else {
                return true
            }
            return snapshot.isStale != old.isStale || snapshot.hasMore != old.hasMore
                || snapshot.capturedAt.timeIntervalSince(old.capturedAt) >= 60
        }
    }
}
