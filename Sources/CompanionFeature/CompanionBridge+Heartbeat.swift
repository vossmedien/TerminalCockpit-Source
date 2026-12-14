import CompanionAPI
import Foundation

public extension CompanionBridge {
    /// A stalled command read or full mirror must not make the Mac disappear from the iPhone.
    /// The heartbeat has no alert subscription and carries no session or question content.
    func publishHeartbeat(
        macName: String, appBuild: String, level: CompanionAccessLevel, now: Date = Date(),
    ) async {
        guard level != .off, !isDisconnecting, !isPublishingHeartbeat, pacing.hold(now: now) != .all,
              now.timeIntervalSince(lastHeartbeat) >= CompanionHeartbeat.interval + 20 || level != lastLevel
        else { return }
        isPublishingHeartbeat = true
        fastPublishCount += 1
        defer {
            isPublishingHeartbeat = false
            fastPublishCount -= 1
            if fastPublishCount == 0 {
                fastPublishWaiters.forEach { $0.resume() }
                fastPublishWaiters.removeAll()
            }
        }
        let generation = connectionGeneration
        do {
            let envelope = try CompanionEnvelope.encode(CompanionHeartbeat(
                macName: macName, appBuild: appBuild, accessLevel: level, sentAt: now, dashboardURL: dashboardURL,
            ), updatedAt: now)
            try await saveUploads([envelope], now: now)
            guard generation == connectionGeneration else { return }
            lastHeartbeat = now
            lastLevel = level
        } catch {
            if generation == connectionGeneration {
                lastError = error.localizedDescription
            }
        }
    }
}
