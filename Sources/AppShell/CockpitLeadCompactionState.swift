import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// Keeps each running Claude lead's post-compaction text current: the lead state from ProjectFeature,
/// written through ClaudeCLIAdapter's file for its hook. Refreshed at most every 30 s and at once when
/// a lead's hook reports `PreCompact` (a compaction takes about a minute, the pass runs every few
/// seconds). Ceiling: the text can be up to 30 s old at an instant `/compact`; the receipts stay
/// authoritative and the text says so.
@MainActor
enum CockpitLeadCompactionState {
    static let interval: TimeInterval = 60
    static let repeatedCompactionWindow: TimeInterval = 60 * 60
    nonisolated static let rolloverNote = """
    [Rollover-Hinweis] Dieser Lead-Verlauf wurde innerhalb einer Stunde mehrfach verdichtet. \
    Halte Zwischenstände kompakt im Projekt-Checkpoint/Execution-State fest und delegiere oder \
    bereinige große Ausgaben, statt wiederholt mit vollem Kontext zu kompaktieren.
    """
    private static var lastPass: Date?
    private static var announced: Set<SessionID> = []
    private static var writtenTiles: Set<SessionID> = []
    static var writtenTilesSnapshot: Set<SessionID> {
        writtenTiles
    }

    private static var compactionEvents: [SessionID: [Date]] = [:]

    static func isDue(compacting: Set<SessionID>, hasActiveLeads: Bool, now: Date) -> Bool {
        let fresh = compacting.subtracting(announced)
        for id in fresh {
            let cutoff = now.addingTimeInterval(-repeatedCompactionWindow)
            compactionEvents[id] = (compactionEvents[id] ?? []).filter { $0 >= cutoff } + [now]
        }
        announced = compacting
        guard hasActiveLeads || !writtenTiles.isEmpty else { return false }
        return !fresh.isEmpty || lastPass.map { now.timeIntervalSince($0) >= interval } ?? true
    }

    static func needsRolloverCheckpoint(_ id: SessionID, now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-repeatedCompactionWindow)
        return (compactionEvents[id] ?? []).filter { $0 >= cutoff }.count >= 2
    }

    static func didPass(written: Set<SessionID>, at now: Date) {
        writtenTiles = written
        lastPass = now
    }

    nonisolated static func contextText(base: String, rollover: Bool, limit: Int) -> String {
        guard rollover else { return base }
        let combined = base + "\n\n" + rolloverNote
        return combined.utf8.count <= limit ? combined : base
    }
}

extension CockpitRootView {
    func refreshLeadCompactionStates(now: Date = Date()) async {
        let running = workspaceSessions.filter {
            $0.isClaudeSession && runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
        }
        let leads = running.filter { isProjectLeadTile($0.id) }.map(\.id)
        let compacting = Set(leads.filter { id in
            if case .hook(event: "PreCompact", _) = ClaudeActivityMonitor.shared.resolutions[id]?.source {
                return true
            }
            return false
        })
        guard CockpitLeadCompactionState.isDue(compacting: compacting, hasActiveLeads: !leads.isEmpty, now: now)
        else { return }
        let delegations = Dictionary(uniqueKeysWithValues: leads.map { ($0, leadDelegationTitles($0)) })
        let rolloverLeads = Set(leads.filter { CockpitLeadCompactionState.needsRolloverCheckpoint($0, now: now) })
        let staleOthers = CockpitLeadCompactionState.writtenTilesSnapshot.subtracting(leads)
        CockpitLeadCompactionState.didPass(written: Set(leads), at: now)
        let inbox = DelegationInbox.standard
        await Task.detached(priority: .utility) {
            for id in staleOthers {
                ClaudeCompactionContext.remove(forTile: id.rawValue)
            }
            guard !leads.isEmpty else { return }
            guard let observation = try? await inbox.completionObservation() else {
                // Without current receipts no state is better than an old one.
                for id in leads {
                    ClaudeCompactionContext.remove(forTile: id.rawValue)
                }
                return
            }
            for id in leads {
                let base = LeadStateDigest.render(
                    lead: id, delegations: delegations[id] ?? [:], observation: observation,
                    limit: ClaudeCompactionContext.byteLimit,
                )
                let text = CockpitLeadCompactionState.contextText(
                    base: base, rollover: rolloverLeads.contains(id), limit: ClaudeCompactionContext.byteLimit,
                )
                ClaudeCompactionContext.write(text, forTile: id.rawValue)
            }
        }.value
    }

    /// The delegations a lead started or still awaits approval for, with the task as title.
    func leadDelegationTitles(_ lead: SessionID) -> [String: String] {
        let links = CockpitWorkerLinks.shared
        var titles: [String: String] = [:]
        for link in links.links.values where link.parent == lead {
            titles[link.delegationID] = link.contract?.acceptanceCriteria.first ?? ""
        }
        for pending in links.approvals where pending.requester == lead {
            titles[pending.id] = pending.task
        }
        return titles
    }
}
