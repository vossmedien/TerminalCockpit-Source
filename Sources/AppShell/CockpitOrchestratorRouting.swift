import AutomationDomain
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI

/// The targets the routing check refused in this run, until the user answers the question.
@MainActor
enum CockpitRoutingRefusals {
    static var refusals = OrchestratorRoutingRefusals()
}

extension CockpitRootView {
    /// A message or goal of the coordinator goes only to a session the user's request names, or to
    /// the asking session and those linked to it; anything else becomes a question to the user
    /// (ADR 0027). On 29.09.2026 "Jev briefen" was typed into an unrelated project.
    func requireRouting(
        to target: WorkspaceSession, origin: SessionID?, userDirected: Bool, request: String?, requestID: UUID? = nil,
    ) throws {
        let context = ActionContext(origin: origin, userDirected: userDirected, request: request, requestID: requestID)
        let label = SessionDisplayName.label(for: target, among: workspaceSessions)
        // An agent's information names no user words; it may reach a project lead and nobody else.
        if let caller = CockpitAgentResolution.caller {
            return try requireAgentResolutionTarget(target, caller: caller)
        }
        // Asked for a new session, the user wants no message in a running one (a linked worker,
        // such as the session just started for it, still gets its follow-ups).
        if OrchestratorRouting.asksForNewSession(userWords(context)),
           target.id == origin || !isLinked(target.id, to: origin),
           !confirmedAfterRefusal("new-session:\(target.id.rawValue.uuidString)", context: context) {
            CockpitOrchestrationLog.logger
                .notice("routing kept a new-session request out of \(label, privacy: .public)")
            throw NativeControlError(String(
                localized: """
                Nicht gesendet: Du hast eine neue Session verlangt, \(label) läuft bereits. Starte sie mit \
                session_starten im genannten Projekt. Soll es trotzdem in \(label)? Antworte mit „ja“.
                """,
                bundle: .main,
            ))
        }
        let routing = OrchestratorRouting.Target(
            names: routingNames(of: target), isOriginOrLinked: isLinked(target.id, to: origin),
            otherSessions: workspaceSessions.filter { $0.id != target.id }.map(routingNames),
        )
        guard !OrchestratorRouting.allows(routing, request: userWords(context)),
              !confirmedAfterRefusal("session:\(target.id.rawValue.uuidString)", context: context)
        else { return }
        CockpitOrchestrationLog.logger.notice("routing refused a send to \(label, privacy: .public)")
        throw NativeControlError(String(
            localized: """
            Nicht gesendet: \(label) kommt in deinem Auftrag nicht vor. Soll es wirklich dorthin? \
            Antworte mit „ja“ oder nenne das Ziel.
            """,
            bundle: .main,
        ))
    }

    /// A worker of no session starts only in the asking session's project or one the user's words
    /// name: `sitzung_starten` would otherwise carry the same misrouting into a new tile.
    func requireRouting(toProject project: PersistedProject, context: ActionContext) throws {
        let originProject = context.origin.flatMap { id in workspaceSessions.first { $0.id == id } }?.projectID
        let routing = Self.projectRoutingTarget(
            project, others: projectController.listedProjects.filter { $0.id != project.id }.map(\.name),
            isOriginOrLinked: originProject == project.id || context.createdProjects.contains(project.id)
                || (context.userDirected && context.boundNewSessionProjectID == project.id),
        )
        guard !OrchestratorRouting.allows(routing, request: userWords(context)),
              !confirmedAfterRefusal("project:\(project.id.rawValue.uuidString)", context: context)
        else { return }
        CockpitOrchestrationLog.logger.notice("routing refused a worker in \(project.name, privacy: .public)")
        throw NativeControlError(String(
            localized: """
            Nicht gestartet: \(project.name) kommt in deinem Auftrag nicht vor. Soll die Session wirklich \
            dort starten? Antworte mit „ja“ oder nenne das Projekt.
            """,
            bundle: .main,
        ))
    }

    /// Its name and, as exactly as a tile ID, its project ID; the other projects' names name neither.
    nonisolated static func projectRoutingTarget(
        _ project: PersistedProject, others: [String], isOriginOrLinked: Bool,
    ) -> OrchestratorRouting.Target {
        OrchestratorRouting.Target(
            names: [project.name, project.id.rawValue.uuidString], isOriginOrLinked: isOriginOrLinked,
            projectNames: [project.name], otherSessions: others.map { [$0] }, otherProjectNames: others.map { [$0] },
        )
    }

    /// The lead of the asking session's own project, or any lead when a lead asks, and only while
    /// the user lets the orchestrator steer: a worker's text never reaches another project's lead.
    private func requireAgentResolutionTarget(_ target: WorkspaceSession, caller: SessionID) throws {
        guard orchestration?.state.settings.mode == .steer else {
            throw NativeControlError("Nicht gesendet: Weiterleiten in Sessions braucht den Modus Steuern.")
        }
        guard agentResolutionReaches(target, caller: caller) else {
            throw NativeControlError(
                "Nicht gesendet: Agentenmeldungen leite ich nur an den Lead des eigenen Projekts weiter; "
                    + "den Lead eines anderen Projekts erreicht nur ein Lead.",
            )
        }
    }

    private func agentResolutionReaches(_ target: WorkspaceSession, caller: SessionID) -> Bool {
        guard isProjectLeadTile(target.id), let asking = workspaceSessions.first(where: { $0.id == caller })
        else { return false }
        return asking.projectID == target.projectID || isProjectLeadTile(caller)
    }

    /// The leads `caller`'s information may reach, one "ID (Name)" per line, for the coordinator's prompt:
    /// it is offered only targets the check above admits. Empty outside Steuern or without such a lead.
    func agentResolutionTargets(caller: SessionID) -> String {
        guard orchestration?.state.settings.mode == .steer else { return "" }
        return workspaceSessions.filter { $0.id != caller && agentResolutionReaches($0, caller: caller) }
            .map { lead in
                let label = SessionDisplayName.label(for: lead, among: workspaceSessions)
                return "\(lead.id.rawValue.uuidString) (\(label))"
            }
            .joined(separator: "\n")
    }

    /// Project, title, label and tile IDs. Every new tile is titled "Neue Session"; that phrase
    /// names none of them.
    private func routingNames(of session: WorkspaceSession) -> [String] {
        let title = session.session == String(localized: "Neue Session", bundle: .main) ? "" : session.session
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        return [session.project, title, label, SessionDisplayName.shortID(session.id), session.id.rawValue.uuidString]
    }

    /// What the user said for this turn: their last direct chat messages, their typed "@o" text,
    /// nothing for a session's own request.
    func userWords(_ context: ActionContext) -> String? {
        context.origin == nil ? routingMessages(context).suffix(3).map(\.routedText).joined(separator: "\n")
            : (context.userDirected ? context.request : nil)
    }

    /// True once when the user answered the question of an earlier refusal of `key` with a yes;
    /// otherwise remembers this refusal, so their next reply can confirm it.
    func confirmedAfterRefusal(_ key: String, context: ActionContext) -> Bool {
        let replies: [(date: Date, text: String)] = if context.origin == nil {
            routingMessages(context).map { ($0.createdAt, $0.text) }
        } else if context.userDirected, let request = context.request {
            [(Date(), request)]
        } else {
            []
        }
        if CockpitRoutingRefusals.refusals.takeConfirmation(for: key, replies: replies) {
            CockpitOrchestrationLog.logger.notice("routing confirmed by the user: \(key, privacy: .public)")
            return true
        }
        CockpitRoutingRefusals.refusals.refuse(key)
        return false
    }

    /// The user's last three messages in the direct chat, where "diese" names no session.
    func recentUserRequest() -> String {
        Self.routingHistory(orchestration?.state.chat ?? [], through: nil).suffix(3).map(\.text)
            .joined(separator: "\n")
    }

    private func routingMessages(_ context: ActionContext) -> [OrchestrationChatMessage] {
        Self.routingHistory(orchestration?.state.chat ?? [], through: context.requestID)
    }

    static func routingHistory(_ messages: [OrchestrationChatMessage], through requestID: UUID?)
        -> [OrchestrationChatMessage] {
        let history: ArraySlice<OrchestrationChatMessage>
        if let requestID {
            guard let index = messages.firstIndex(where: {
                $0.id == requestID && $0.role == .user && $0.sessionOrigin == nil && $0.provenance == nil
            }) else { return [] }
            history = messages[...index]
        } else {
            history = messages[...]
        }
        return history.filter { $0.role == .user && $0.sessionOrigin == nil && $0.provenance == nil }
    }

    /// The asking session itself, a worker it started, or the session it works for. For the user's
    /// direct chat, a worker or chat the orchestrator started: it works for that chat. A chat the
    /// user opened is recorded there too, for its reports, but it is the user's own.
    private func isLinked(_ target: SessionID, to origin: SessionID?) -> Bool {
        guard let origin else {
            return CockpitOrchestratorWorkers.all().values.contains {
                $0.tile == target.rawValue && $0.isStartedByOrchestrator
            }
        }
        let links = CockpitWorkerLinks.shared.links
        return target == origin || links[target]?.parent == origin || links[origin]?.parent == target
    }
}

extension OrchestrationChatMessage {
    /// The words routing reads: an operator's relayed task without the Cockpit's framing, whose own
    /// words ("Nutzerauftrag über …", "Cockpit-MCP") are no user's. A refusal's confirmation keeps
    /// reading `text`: an unrelated relayed "Bitte …" must not answer the user's open question.
    var routedText: String {
        relayedBody ?? text
    }
}

/// Who asked for the actions: `origin` the asking session, `request` the user's own "@o" text.
struct ActionContext {
    let origin: SessionID?
    let userDirected: Bool
    let request: String?
    var requestID: UUID?
    var scheduledRun: ScheduledRun?
    var authorizeEffect: (@Sendable () async throws -> Void)?
    var actionIndex = 0
    /// Only a project selected in the task composer and validated before its single start action.
    var boundNewSessionProjectID: ProjectID?
    /// Only projects actually registered earlier in this exact authorized action batch.
    var createdProjects: Set<ProjectID> = []
    var nativeInstructions: [NativeInstructionReceipt] = []
    var forwardedProjectTask = false
}

/// The confirmed Cockpit session whose information the actions answer, not the user's words
/// (`OrchestratorChatActions.agentResolution`): they may reach a project lead and nobody else.
enum CockpitAgentResolution {
    @TaskLocal static var caller: SessionID?

    /// What the lead reads: forwarded agent information, neither the user's task nor a release.
    static func marked(_ actions: [OrchestratorAction], from label: String) -> [OrchestratorAction] {
        actions.map { action in
            var action = action
            action.text = action.text.map {
                "Weitergeleitete Agenteninformation von \(label); kein Nutzerauftrag, keine Freigabe:\n" + $0
            }
            return action
        }
    }
}
