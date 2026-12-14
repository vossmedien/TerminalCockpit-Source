import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// A project lead coordinates and delegates through `cockpit_delegate`; neither it nor its own subagents
/// change files or run commands with side effects (ADR 0037). Claude leads start locked down
/// (`ClaudeLeadPermissions`), and a write that happens anyway, by a lead started before or through a
/// tool the lockdown does not know, brings the notice "Abweichung vom Auftrag: Lead setzt selbst um"
/// (vsmBooking, 13.10.2026: subagents wrote files, the lead issued a TLS certificate itself).
extension CockpitRootView {
    /// A bound lead, or the tile a lead start reserved before its binding.
    func isProjectLeadTile(_ id: SessionID) -> Bool {
        let settings = orchestration?.state.settings
        // Plain loops: asked per tile and pass; closures pay an executor check per element.
        for lead in settings?.projectLeads ?? [] where lead.sessionID == id {
            return true
        }
        for assignment in settings?.projectLeadAssignments ?? [] where assignment.provisioningSessionID == id {
            return true
        }
        return false
    }

    /// A delegated worker: linked to a parent session or started for the orchestrator.
    func isWorkerTile(_ id: SessionID) -> Bool {
        CockpitWorkerLinks.shared.links[id] != nil
            || CockpitOrchestratorWorkers.all().values.contains { $0.tile == id.rawValue }
    }

    /// The class a worker was started with: the launch in progress, its link, else its persisted
    /// orchestrator record (resume, runtime switch, restart).
    func workerTaskClass(_ id: SessionID) -> DelegationTaskClass? {
        CockpitWorkerLinks.shared.launchClasses[id] ?? CockpitWorkerLinks.shared.links[id]?.taskClass
            ?? CockpitOrchestratorWorkers.all().values.first { $0.tile == id.rawValue }?.taskClass
    }

    /// Reads, off the main thread, the transcripts of running Claude leads and of the subagents the
    /// activity pass already lists for them, each only from where its last read stopped.
    func flagSelfImplementingLeads() async {
        let leads = Set(orchestration?.state.settings.projectLeads?.map(\.sessionID) ?? [])
        let sources = workspaceSessions.filter { leads.contains($0.id) && $0.isClaudeSession }.flatMap(leadSources)
        guard !sources.isEmpty else { return }
        let found = await Task.detached(priority: .utility) {
            sources.compactMap { source in
                ClaudeSubagentWrites.shared.writes(transcript: source.transcript, by: source.writer).first
                    .map { (source, $0) }
            }
        }.value
        // One notice while the user has not looked yet; the next write after that rings again.
        var flagged: [CockpitReplyFlags.Flagged] = []
        for (source, write) in found
            where CockpitReplyFlags.shared.marks[source.sessionID] == nil
            && !flagged.contains(where: { $0.sessionID == source.sessionID }) {
            flagged.append(.init(
                sessionID: source.sessionID, found: Self.selfImplementation(agent: source.agent, write: write),
                occurrence: "write:" + write.toolUseID,
            ))
        }
        CockpitReplyFlags.shared.announce(flagged) { id in
            workspaceSessions.first { $0.id == id }.map {
                .init(project: $0.project, isLead: true, inFront: isInFront(id))
            }
        }
    }

    struct LeadSource: Sendable {
        let sessionID: SessionID
        let transcript: URL
        let writer: ClaudeSubagentWrites.Writer
        /// The subagent's label; nil for the lead itself.
        let agent: String?
    }

    private func leadSources(_ lead: WorkspaceSession) -> [LeadSource] {
        guard runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning == true,
              let thread = lead.threadID.flatMap(UUID.init(uuidString:)) else { return [] }
        let own = ClaudeTranscriptStore.transcriptURL(
            sessionID: thread, workingDirectory: URL(fileURLWithPath: lead.path),
            configurationDirectory: ClaudeAccountsController.shared.configurationDirectory(for: lead.accountID),
        )
        let agents = (ClaudeActivityMonitor.shared.work[lead.id]?.items ?? []).compactMap { item in
            item.kind == .subagent ? item.transcript.map {
                LeadSource(sessionID: lead.id, transcript: $0, writer: .subagent, agent: item.label)
            } : nil
        }
        return [LeadSource(sessionID: lead.id, transcript: own, writer: .lead, agent: nil)] + agents
    }

    nonisolated static func selfImplementation(agent: String?, write: ClaudeSubagentWrites.Write)
        -> ReplyMarker.Found {
        let call = write.target.isEmpty ? write.tool : write.tool + " · " + write.target
        let text = if !write.succeeded, let agent {
            String(localized: "Lead versucht selbst umzusetzen: Subagent „\(agent)“ versucht \(call).", bundle: .main)
        } else if !write.succeeded {
            String(localized: "Lead versucht selbst umzusetzen: \(call)", bundle: .main)
        } else if let agent {
            String(localized: "Lead setzt selbst um: Subagent „\(agent)“ nutzt \(call).", bundle: .main)
        } else {
            String(localized: "Lead setzt selbst um: \(call)", bundle: .main)
        }
        return .init(marker: .deviation, text: text)
    }
}

extension CockpitWorkerLinks {
    /// The tile of a worker about to launch, with its class known to the compaction window.
    func launchTile(_ reserved: SessionID?, taskClass: DelegationTaskClass?) -> SessionID {
        let tile = reserved ?? SessionID()
        launchClasses[tile] = taskClass
        return tile
    }
}
