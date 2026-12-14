import CoreDomain
import Foundation
import OrchestrationFeature

/// What decides whether a project's assigned lead tile takes over from a manually chosen binding.
struct CockpitAssignedLeadTakeover {
    var separateTile: Bool
    var assignedHasLeadRole: Bool
    var boundHasLeadRole: Bool
    var boundIsHeld: Bool
    var assignedAccountHeld: Bool
    var assignedStopped: Bool
    /// Bound already, or a tile the lead upkeep can really start; otherwise the bound tile keeps saying so.
    var assignedCanRun: Bool
    var userInputWaits: Bool
}

/// A binding can name a tile the user once chose while the role and the assignment stay on the
/// project's own lead tile. A runtime switch then moves that lead tile and leaves the binding behind:
/// AhoiBrowser's message waited at a held worker tile although its lead had moved to a free account
/// (1.11.2026). Only a waiting user message starts this, and only when the bound tile cannot take it;
/// a choice made since gives that tile the role, and then nothing moves (ADR 0055 point 21 stays).
extension CockpitRootView {
    static func assignedLeadTakesOver(_ takeover: CockpitAssignedLeadTakeover) -> Bool {
        takeover.separateTile && takeover.assignedHasLeadRole && !takeover.boundHasLeadRole
            && takeover.boundIsHeld && !takeover.assignedAccountHeld && !takeover.assignedStopped
            && takeover.assignedCanRun && takeover.userInputWaits
    }

    /// A waiting user message starts the takeover, the Mac's own and the iPhone's project-chat message alike.
    static func waitingInputStartsTakeover(_ receipt: NativeInstructionReceipt, binding: ProjectLeadBinding) -> Bool {
        receipt.projectLead == binding && followsAnyLead(receipt)
    }

    private func explicitLeadRole(_ id: SessionID) -> Bool {
        Self.isExplicitProjectLeadRole(CockpitSessionRoles.shared.roles[id]?.name ?? "")
    }

    /// The tile that takes over, when `binding` is such a leftover. Also tells the hold notice that a
    /// waiting message is on its way, so the user does not hear of a wait that ends by itself.
    func assignedLeadTile(replacing binding: ProjectLeadBinding) -> WorkspaceSession? {
        let assignment = orchestration?.state.settings.projectLeadAssignments?
            .first { $0.projectID == binding.projectID }
        guard let assignment, assignment.id != binding.id,
              let tile = workspaceSessions.first(where: { $0.id == assignment.provisioningSessionID }),
              tile.projectID == binding.projectID, let bound = projectLeadSession(binding) else { return nil }
        let takesOver = Self.assignedLeadTakesOver(.init(
            separateTile: tile.id != bound.id, assignedHasLeadRole: explicitLeadRole(tile.id),
            boundHasLeadRole: explicitLeadRole(bound.id), boundIsHeld: leadAccountHold(bound) != nil,
            assignedAccountHeld: accountHold(tile.accountID) != nil, assignedStopped: scopeStopped(tile),
            assignedCanRun: assignedTileCanRun(tile),
            userInputWaits: NativeInstructionJournal.shared.waitingRecords().contains {
                Self.waitingInputStartsTakeover($0.receipt, binding: binding)
            },
        ))
        return takesOver ? tile : nil
    }

    private func assignedTileCanRun(_ tile: WorkspaceSession) -> Bool {
        guard CockpitProjectLeadInputFollowMemory.failedAdoptions[tile.id, default: 0] < 3 else { return false }
        return tile.threadID != nil
            || (tile.isClaudeSession && Self.leadAwaitsRestoration(tile) && !CockpitManualGoalPauses.holds(tile))
    }

    /// A tile without a conversation starts first; the next upkeep binds what it started with, and
    /// `followProjectLeadChanges` moves the message. True while this upkeep pass is taken up by it.
    func adoptAssignedProjectLead(_ binding: ProjectLeadBinding) async -> Bool {
        guard let controller = orchestration, let tile = assignedLeadTile(replacing: binding),
              let assignment = controller.state.settings.projectLeadAssignments?
              .first(where: { $0.projectID == binding.projectID }) else { return false }
        guard let thread = tile.threadID, !thread.isEmpty else {
            await restoreDormantLead(tile, claim: nil) { controller.projectLead(for: binding.projectID) == binding }
            return true
        }
        let rebound = ProjectLeadBinding(
            id: assignment.id, projectID: tile.projectID, sessionID: tile.id, accountID: tile.accountID,
            historyAccountID: tile.effectiveHistoryAccountID, threadID: thread,
        )
        do {
            try await controller.bindProjectLead(rebound)
        } catch {
            CockpitProjectLeadInputFollowMemory.failedAdoptions[tile.id, default: 0] += 1
            CockpitOrchestrationLog.logger.error("assigned lead \(tile.id.rawValue, privacy: .public) not bound")
            return false
        }
        CockpitProjectLeadInputFollowMemory.failedAdoptions[tile.id] = nil
        await rejectReboundProjectLeadInputs(rebound)
        CockpitOrchestrationLog.logger.notice("""
        project \(tile.projectID.rawValue, privacy: .public) lead moved to its assigned tile \
        \(tile.id.rawValue, privacy: .public)
        """)
        return true
    }
}
