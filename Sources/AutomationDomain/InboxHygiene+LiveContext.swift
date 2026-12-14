import CoreDomain
import Foundation

/// Optional live workspace facts supplied by AppShell so hygiene can immediately reconcile obsolete
/// notices, stopped projects and dead questions without waiting for the wall-clock cap (TC#320).
/// Nil collections mean "unknown right now" and never trigger speculative archiving.
public struct InboxHygieneContext: Equatable, Sendable {
    public var stoppedProjects: Set<ProjectID>
    public var stoppedSessions: Set<SessionID>
    public var activeSessions: Set<SessionID>?
    /// Sessions whose process runs (or rests to wake for its next input). An open tile whose process ended is
    /// no longer active for its stall entries: those belong to the project lead (TC#346). Nil: unknown.
    public var runningSessions: Set<SessionID>?
    /// Stall entries the stall guard itself keeps in the user's inbox (no lead to take them, or only the user
    /// can settle them); hygiene leaves those to the guard. Nil: unknown, the running rule does not apply.
    public var heldStallEvents: Set<String>?
    public var liveQuestionEventIDs: Set<String>?
    public var activeOverdueBoardKeys: Set<String>?
    public var activeStuckReportFiles: Set<String>?
    public var activeWorkPackageIDs: Set<OrchestrationWorkPackageID>?
    public var staleQuestionGrace: TimeInterval

    public init(
        stoppedProjects: Set<ProjectID> = [],
        stoppedSessions: Set<SessionID> = [],
        activeSessions: Set<SessionID>? = nil,
        runningSessions: Set<SessionID>? = nil,
        heldStallEvents: Set<String>? = nil,
        liveQuestionEventIDs: Set<String>? = nil,
        activeOverdueBoardKeys: Set<String>? = nil,
        activeStuckReportFiles: Set<String>? = nil,
        activeWorkPackageIDs: Set<OrchestrationWorkPackageID>? = nil,
        staleQuestionGrace: TimeInterval = 5 * 60,
    ) {
        self.stoppedProjects = stoppedProjects
        self.stoppedSessions = stoppedSessions
        self.activeSessions = activeSessions
        self.runningSessions = runningSessions
        self.heldStallEvents = heldStallEvents
        self.liveQuestionEventIDs = liveQuestionEventIDs
        self.activeOverdueBoardKeys = activeOverdueBoardKeys
        self.activeStuckReportFiles = activeStuckReportFiles
        self.activeWorkPackageIDs = activeWorkPackageIDs
        self.staleQuestionGrace = staleQuestionGrace
    }
}

extension InboxHygiene {
    /// Archives notices whose live cause has ended, whose project/session was deliberately stopped, or
    /// waiting questions that are no longer live on the desk (TC#320).
    static func reconcileLiveState(
        _ items: [InboxItem], now: Date, context: InboxHygieneContext, into plan: inout InboxHygienePlan,
    ) {
        for item in items {
            let event = item.event
            if event.id.hasPrefix("board-ready-overdue|"), event.status == .failed,
               let activeKeys = context.activeOverdueBoardKeys,
               boardReadyOverdueResolved(event.id, activeKeys: activeKeys) {
                plan.archive.insert(item.id)
                continue
            }
            if event.id.hasPrefix("worker-report-stuck|"), event.status == .failed,
               let activeFiles = context.activeStuckReportFiles,
               stuckReportResolved(event.id, activeFiles: activeFiles) {
                plan.archive.insert(item.id)
                continue
            }
            if event.id.hasPrefix("stall-guard|"), [.waiting, .failed].contains(event.status),
               stallGuardObsolete(event, now: now, context: context) {
                plan.archive.insert(item.id)
                continue
            }
            if event.id.hasPrefix("work-package|"), [.waiting, .failed].contains(event.status),
               let activePackages = context.activeWorkPackageIDs,
               workPackageWithdrawn(event, activePackages: activePackages) {
                plan.archive.insert(item.id)
                continue
            }
            if event.kind == .question, event.status == .waiting,
               questionObsolete(event, now: now, context: context) {
                plan.supersede.insert(item.id)
                plan.archive.insert(item.id)
            }
        }
    }

    private static func boardReadyOverdueResolved(_ id: String, activeKeys: Set<String>) -> Bool {
        let keys = id.dropFirst("board-ready-overdue|".count)
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return keys.isEmpty || keys.allSatisfy { !activeKeys.contains($0) }
    }

    private static func stuckReportResolved(_ id: String, activeFiles: Set<String>) -> Bool {
        let rest = id.dropFirst("worker-report-stuck|".count)
        guard let lastPipe = rest.lastIndex(of: "|") else { return false }
        var report = String(rest[..<lastPipe])
        if report.hasPrefix("worker-report:") {
            report = String(report.dropFirst("worker-report:".count))
        }
        if let atSign = report.firstIndex(of: "@") {
            report = String(report[..<atSign])
        }
        guard !report.isEmpty else { return false }
        return !activeFiles.contains(report)
    }

    private static func stallGuardObsolete(
        _ event: InboxEvent, now: Date, context: InboxHygieneContext,
    ) -> Bool {
        if isStopped(event.source, context: context) {
            return true
        }
        // An open tile whose process ended is no longer active: its stall belongs to the lead (TC#346),
        // unless the stall guard keeps the entry for the user itself.
        if let running = context.runningSessions, let held = context.heldStallEvents,
           let sessionID = event.source.sessionID, !running.contains(sessionID), !held.contains(event.id) {
            return true
        }
        if let active = context.activeSessions {
            if let sessionID = event.source.sessionID {
                return !active.contains(sessionID)
            }
            let subject = String(event.id.dropFirst("stall-guard|".count))
            if let uuid = UUID(uuidString: subject) {
                return !active.contains(SessionID(rawValue: uuid))
            }
            if now.timeIntervalSince(event.updatedAt) >= staleAfter {
                return true
            }
        }
        return false
    }

    private static func workPackageWithdrawn(
        _ event: InboxEvent, activePackages: Set<OrchestrationWorkPackageID>,
    ) -> Bool {
        let packageID = event.source.workPackageID
            ?? UUID(uuidString: String(event.id.dropFirst("work-package|".count)))
            .map(OrchestrationWorkPackageID.init(rawValue:))
        guard let packageID else { return false }
        return !activePackages.contains(packageID)
    }

    private static func questionObsolete(
        _ event: InboxEvent, now: Date, context: InboxHygieneContext,
    ) -> Bool {
        if isStopped(event.source, context: context) {
            return true
        }
        if let active = context.activeSessions, let sessionID = event.source.sessionID, !active.contains(sessionID) {
            return true
        }
        if let live = context.liveQuestionEventIDs, !live.contains(event.id),
           now.timeIntervalSince(event.updatedAt) >= context.staleQuestionGrace {
            return true
        }
        return false
    }

    private static func isStopped(_ source: InboxSource, context: InboxHygieneContext) -> Bool {
        if let projectID = source.projectID, context.stoppedProjects.contains(projectID) {
            return true
        }
        if let sessionID = source.sessionID, context.stoppedSessions.contains(sessionID) {
            return true
        }
        return false
    }
}
