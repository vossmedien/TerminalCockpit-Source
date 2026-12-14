import CoreDomain
import Darwin
import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// The one read of "does this tile deliver a release right now?" (SPAR-AC-9). Control stop, close, pause
/// and runtime switch each take down only their own tile, so only that tile's own delivery refuses them:
/// it holds its project's release lease, or it created the candidate whose build really runs.
/// 26.11.2026 (#159, E2E 2012): any lease in the project refused every stop, and lead FBA3B6 could not
/// stop its worker 5F62AC6F while EC33C3 held the lease for candidate 2013. The runtime switch had the
/// same narrowing since 16.11.2026 (085).
extension CockpitRootView {
    /// A session knows its worktree, not always its project: both map to the same release channel. A
    /// candidate left `building` by a killed helper (`kill -9`) has no living build process and binds
    /// nothing, so it never blocks its creator's stop forever.
    func runningDeliveryReason(of session: SessionID, sessionPath: String, now: Date = Date()) -> String? {
        let path = releaseProjectPath(sessionPath)
        guard let summary = ReleaseChannelSummary.load(projectPath: path, now: now) else { return nil }
        return Self.sessionDeliveryReason(
            summary, session: session, project: URL(fileURLWithPath: path).standardizedFileURL.path,
            buildRunning: Self.releaseBuildRuns(summary.candidateProcessID),
        )
    }

    nonisolated static func sessionDeliveryReason(
        _ summary: ReleaseChannelSummary, session: SessionID, project: String, buildRunning: Bool,
    ) -> String? {
        summary.deliveryReason(
            of: "session:" + session.rawValue.uuidString.lowercased(), project: project, buildRunning: buildRunning,
        )
    }

    /// A recorded build PID whose process still exists. A missing PID is no proof of a running build,
    /// so a candidate without one never blocks a stop.
    static func releaseBuildRuns(_ processID: Int32?) -> Bool {
        guard let processID, processID > 1 else { return false }
        if kill(processID, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    private func releaseProjectPath(_ sessionPath: String) -> String {
        let projects = projectController.listedProjects
        let session = URL(fileURLWithPath: sessionPath).standardizedFileURL.path
        let project = projects.first { URL(fileURLWithPath: $0.canonicalPath).standardizedFileURL.path == session }
            ?? projects.first { CockpitWorktrees.projectID(containing: sessionPath) == $0.id }
        return project?.canonicalPath ?? sessionPath
    }
}
