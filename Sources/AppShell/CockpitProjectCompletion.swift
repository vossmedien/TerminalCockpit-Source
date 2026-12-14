import CoreDomain
import CryptoKit
import Foundation

/// Completion is work evidence, independent of whether its tile is still open.
@MainActor
enum CockpitProjectCompletion {
    static func completedTasks(
        sessions: [WorkspaceSession], visible: Set<SessionID>, leads: Set<SessionID>,
        tasks: [OrchestrationTask], links: [SessionID: WorkerLink], goals: [SessionID: SessionGoalSnapshot],
        running: Set<SessionID>,
    ) -> [SessionID: OrchestrationTask] {
        let grouped = Dictionary(grouping: tasks.filter { !$0.isArchived }) { $0.responsibleSession?.sessionID }
        var completed: [SessionID: OrchestrationTask] = [:]
        for session in sessions where !leads.contains(session.id) {
            let current = (grouped[session.id] ?? []).filter {
                $0.responsibleSession.map { OrchestrationCurrentSession.matches($0, session) } == true
            }
            if session.isClaudeSession {
                completed[session.id] = completedClaudeTask(
                    current, session: session, running: running.contains(session.id),
                    link: links[session.id], goal: goals[session.id],
                )
                continue
            }
            guard current.filter({ $0.source.kind != .nativeGoal }).allSatisfy({
                $0.snapshot.status == .completed && $0.snapshot.blocker == nil
            }),
                let task = current.filter({ $0.source.kind == .nativeGoal })
                .max(by: { ($0.source.nativeGoalCreatedAt ?? 0) < ($1.source.nativeGoalCreatedAt ?? 0) }),
                task.snapshot.blocker == nil,
                CockpitCompletedSessionClosure.permits(task, session: session, link: links[session.id])
            else { continue }
            if let goal = goals[session.id] {
                guard goal.state == .complete, goal.objective == task.source.goal,
                      session.isClaudeSession || goal.native?.createdAt == task.source.nativeGoalCreatedAt
                else { continue }
            } else if visible.contains(session.id) {
                continue
            }
            if let link = links[session.id] {
                guard link.projectID.map({ $0 == session.projectID }) ?? true else { continue }
                if let goal = link.handoff?.goal, goal != task.source.goal {
                    continue
                }
            }
            completed[session.id] = task
        }
        return completed
    }

    /// Claude's transcript Goal never becomes a Codex native-goal task. Its accepted return and
    /// current supervised completion still bind the legacy Goal to the original worker.
    private static func completedClaudeTask(
        _ current: [OrchestrationTask], session: WorkspaceSession, running: Bool,
        link: WorkerLink?, goal: SessionGoalSnapshot?,
    ) -> OrchestrationTask? {
        guard let link, link.reported, link.accepted == true, link.reportedAt != nil,
              link.projectID == nil || link.projectID == session.projectID,
              current.allSatisfy({ $0.snapshot.status == .completed && $0.snapshot.blocker == nil }),
              let task = current.last(where: { $0.source.kind == .explicitInstruction }),
              !task.source.goal.isEmpty || task.source.reference == "automatic-session-assignment"
        else { return nil }
        if let original = link.handoff?.goal, !task.source.goal.isEmpty, original != task.source.goal {
            return nil
        }
        if let goal {
            let expected = link.handoff?.goal ?? task.source.goal
            guard goal.state == .complete, goal.objective?.isEmpty == false,
                  expected.isEmpty || goal.objective == expected
                  || goal.objective == String(CockpitClaudeGoals.command(for: expected).dropFirst(6))
            else { return nil }
        } else if running {
            return nil
        }
        return task
    }

    static func isIdleLeadAssignment(
        _ task: OrchestrationTask, session: WorkspaceSession, isLead: Bool,
        status: SessionStatus?, goal: SessionGoalSnapshot?,
    ) -> Bool {
        isLead && status == .ready && goal?.state == .absent
            && task.source.kind == .explicitInstruction && task.source.reference == "automatic-session-assignment"
            && task.source.goal.isEmpty && task.snapshot.status == .unknown && task.snapshot.blocker == nil
            && task.snapshot.currentStep == nil && task.snapshot.completionCriteria.isEmpty
            && task.snapshot.dependencies.isEmpty && !task.snapshot.recordsUserDecision
            && task.responsibleSession.map { OrchestrationCurrentSession.matches($0, session) } == true
    }

    static func finishedProjects(
        sessions: [WorkspaceSession], visible: Set<SessionID>, leads: Set<SessionID>, completed: Set<SessionID>,
        statuses: [SessionID: SessionStatus], blocked: Set<ProjectID>,
    ) -> Set<ProjectID> {
        Set(Dictionary(grouping: sessions, by: \.projectID).compactMap { project, sessions in
            guard !blocked.contains(project) else { return nil }
            let relevant = sessions.filter { visible.contains($0.id) || completed.contains($0.id) }
            let workers = relevant.filter { !leads.contains($0.id) }
            guard !workers.isEmpty, workers.allSatisfy({ completed.contains($0.id) }),
                  relevant.allSatisfy({ [.ready, .done, .stopped].contains(statuses[$0.id] ?? .checking) })
            else { return nil }
            return project
        })
    }

    /// Only semantic source/receipt changes restart the existing quiet interval.
    static func identity(_ task: OrchestrationTask, session: WorkspaceSession, link: WorkerLink?) -> [String] {
        [
            session.accountID.rawValue.uuidString, session.effectiveHistoryAccountID.rawValue.uuidString,
            session.projectID.rawValue.uuidString, session.threadID ?? "", session.path,
            task.id.rawValue.uuidString, String(task.source.nativeGoalCreatedAt ?? 0), task.source.goal,
            link?.delegationID ?? "", link?.reportedAt?.timeIntervalSince1970.description ?? "",
        ]
    }

    static func presentationIdentity(
        lead: ProjectLeadBinding, parts: [String], manualOpenAt: Date?,
    ) -> String? {
        let binding = [
            lead.id.uuidString,
            lead.projectID.rawValue.uuidString,
            lead.sessionID.rawValue.uuidString,
            lead.accountID.rawValue.uuidString,
            lead.historyAccountID.rawValue.uuidString,
            lead.threadID,
        ]
        guard let data = try? JSONEncoder().encode([
            binding,
            parts,
            [manualOpenAt?.timeIntervalSince1970.description ?? ""],
        ])
        else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
