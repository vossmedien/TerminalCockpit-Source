import CoreDomain
import Foundation
import SessionInsightFeature

/// A project lead's role is no goal: "Projekt-Lead · wingtsu Dauerhafte Projektkoordination" is never met,
/// so Claude's goal check started a turn after every turn until the session asked the user to clear it
/// (wingtsu after a handoff from Codex, Rechnungs-Automation with the monitor request, 13.10.2026). A lead
/// gets a native goal only for a concrete request it can finish, such as its first request; the role
/// stands in its instructions (ADR 0037).
enum ProjectLeadGoal {
    static let prefix = "Projekt-Lead ·"
    /// What opening a lead's chat sends as its first request: availability, never a finishable task.
    static let activationRequest = "Übernimm die Projektkoordination. Lies die Projektbeschreibung und den "
        + "aktuellen Stand der Sessions und Aufgaben. Sei für Fragen und Delegationen des Nutzers erreichbar."

    /// Every role body a lead launch ever carried after its header; whitespace differences do not matter.
    static func isRoleBody(_ body: String) -> Bool {
        let monitor = CockpitRootView.monitorRequest(for: .init(id: ProjectID(), name: "", canonicalPath: "/"))
        return [monitor, activationRequest].map(normalized).contains(normalized(body))
    }

    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Only the exact old role marker or the complete old monitor request is a role goal.
    /// Other prefixed or mixed requests are real work until proven otherwise.
    static func isRoleGoal(_ objective: String, projectName: String? = nil) -> Bool {
        let text = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(prefix) else { return false }
        let suffix = " Dauerhafte Projektkoordination"
        if !text.contains("\n"), text.hasSuffix(suffix) {
            let name = text.dropFirst(prefix.count).dropLast(suffix.count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return !name.isEmpty && (projectName == nil || name == projectName)
        }
        guard let split = text.range(of: "\n\n") else { return false }
        let header = text[..<split.lowerBound].components(separatedBy: "\n")
        guard header.count == 2, header[1].hasPrefix("Erste Anfrage: "),
              UUID(uuidString: String(header[1].dropFirst("Erste Anfrage: ".count))) != nil else { return false }
        let name = header[0].dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, projectName == nil || name == projectName else { return false }
        return isRoleBody(String(text[split.upperBound...]))
    }
}

/// Role goals a lead still had from before; each is ended once per session and objective, and a Codex
/// lead's goal is read once per thread and run.
@MainActor
enum CockpitLeadRoleGoals {
    static var ended = Set<String>()
    static var readCodexThreads = Set<String>()
    /// A failed read is tried again after this long, not on every pass.
    static var failedReads: [String: Date] = [:]
    /// Ends not confirmed, by session and objective.
    static var failedEnds: [String: Date] = [:]
    static let retryAfter: TimeInterval = 5 * 60

    /// Every open objective of a goal-free session ends; a worker's goal is never touched here.
    static func endsGoal(_ objective: String, isGoalFree: Bool) -> Bool {
        isGoalFree && !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension CockpitRootView {
    /// Ends, by the existing goal-end path (`endSessionGoal`), any open goal of a lead or of the
    /// orchestrator's session, once per session and objective: role goals (eight Codex leads stood
    /// paused or blocked on theirs, 13.10.2026, ADR 0037) and, since 18.10.2026, concrete requests too.
    /// Claude's `/goal` and Codex's thread goal alike.
    func endLeadRoleGoals(now: Date = Date()) async {
        refreshGoalFreeRoles()
        for session in workspaceSessions where CockpitGoalFreeRoles.refuses(session.id) {
            guard let objective = await openLeadGoal(session),
                  CockpitLeadRoleGoals.endsGoal(objective, isGoalFree: true) else { continue }
            let key = session.id.rawValue.uuidString + "|" + objective
            guard !CockpitLeadRoleGoals.ended.contains(key),
                  now.timeIntervalSince(CockpitLeadRoleGoals.failedEnds[key] ?? .distantPast)
                  >= CockpitLeadRoleGoals.retryAfter
            else { continue }
            do {
                _ = try await endSessionGoal(
                    session, reason: CockpitGoalFreeRoles.refusal, expectedObjective: objective,
                )
                CockpitLeadRoleGoals.ended.insert(key)
                CockpitLeadRoleGoals.failedEnds[key] = nil
                CockpitOrchestrationLog.logger.notice("ended a lead role goal in \(session.project, privacy: .public)")
            } catch {
                // Tried again after `retryAfter`, with the goal read anew.
                CockpitLeadRoleGoals.failedEnds[key] = now
                if let thread = session.threadID {
                    CockpitLeadRoleGoals.readCodexThreads.remove(thread)
                    CockpitLeadRoleGoals.failedReads[thread] = now
                }
                CockpitOrchestrationLog.logger.notice("lead role goal end unconfirmed: \(error, privacy: .public)")
            }
        }
    }

    /// The objective of a goal not complete: Claude's from the activity pass, Codex's read once.
    private func openLeadGoal(_ session: WorkspaceSession) async -> String? {
        if session.isClaudeSession {
            guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
                  let goal = ClaudeActivityMonitor.shared.goalObservation(for: session),
                  [.active, .paused, .blocked, .usageLimited].contains(goal.state)
            else { return nil }
            return goal.objective
        }
        guard let commands = sessionCommands, let thread = session.threadID,
              !CockpitLeadRoleGoals.readCodexThreads.contains(thread),
              Date().timeIntervalSince(CockpitLeadRoleGoals.failedReads[thread] ?? .distantPast)
              >= CockpitLeadRoleGoals.retryAfter
        else { return nil }
        do {
            let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread)
            CockpitLeadRoleGoals.readCodexThreads.insert(thread)
            return goal.flatMap { $0.state == .complete ? nil : $0.objective }
        } catch {
            CockpitLeadRoleGoals.failedReads[thread] = Date()
            return nil
        }
    }
}
