import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#41: a correction round after `changesRequested` starts from the board although the item still carries
/// the first round's binding. A binding holds nothing once its worker tile is closed or its delegation
/// finished (TC#399, below): the click starts as if it were not there, the new
/// binding replaces it, and the lead's decision goes to the new worker as briefing context. Any other
/// binding is running work and refuses the start as before.
/// TC#399: a ticket back in „Bereit“ or „Briefing“ (a failed journey, a hand reset) whose delegation already ended
/// (reported, accepted, ended, declined, failed start, superseded) is released too, also with its tile still open:
/// on 11.12.2026 #320 stayed bound to the finished board start board-320-ac5214dc41950977 and the lead had to fall
/// back to „kein Ticket“. A started worker keeps its binding (no second parallel start).
enum CockpitBoardStaleBinding {
    /// The columns a released binding is hidden in: those a lead's start takes (`BoardStartRule.lead`).
    static let releasedColumns: Set<BoardColumn> = [.bereit, .briefing]
    /// Receipt states of a delegation whose worker no longer runs.
    static let finishedStates: Set<ExternalDelegationReceipt.State> = [.reported, .ended, .declined, .failedStart]

    /// The binding still belongs to running work; the item does not start.
    struct Held: LocalizedError {
        var errorDescription: String? {
            CockpitBoardStart.unstartable
        }
    }

    /// The board as the new start reads it: the released binding is not on the ready item, so
    /// `BoardWorkflow.start` starts and its one write puts the new binding in its place. Nothing is written
    /// before the new worker runs: a start that fails keeps the old binding, and with it the way to the
    /// lead's decision for the next click.
    struct Board: BoardPort {
        let board: any BoardPort
        let released: BoardWorkBinding

        func item(_ reference: BoardIssueReference) async throws -> BoardItem {
            var item = try await board.item(reference)
            if item.binding == released, CockpitBoardStaleBinding.releasedColumns.contains(item.column) {
                item.binding = nil
            }
            return item
        }

        func write(_ item: BoardItem, expectedRevision: String) async throws -> BoardItem {
            try await board.write(item, expectedRevision: expectedRevision)
        }

        func comment(on reference: BoardIssueReference, text: String) async throws {
            try await board.comment(on: reference, text: text)
        }
    }

    /// `openSessions`: the lowercased IDs of the open tiles and of running hidden ones. A closed tile releases;
    /// an open one only once its delegation finished (`finishedStates`, superseded), never without a receipt.
    static func isReleased(
        _ binding: BoardWorkBinding, openSessions: Set<String>, receipt: ExternalDelegationReceipt?,
    ) -> Bool {
        guard openSessions.contains(binding.sessionID.lowercased()) else { return true }
        guard let receipt else { return false }
        return finishedStates.contains(receipt.state) || receipt.isSuperseded
    }

    /// The board to start a ready item on and the lead's last decision on its old delegation as a section
    /// for the new task ("" when none is recorded). An item without binding or outside "Bereit" keeps the
    /// board as it is; `BoardWorkflow.start` judges it. The receipt files are read off the caller's executor.
    static func released(
        _ reference: BoardIssueReference, on board: any BoardPort, openSessions: Set<String>, inbox: DelegationInbox,
    ) async throws -> (board: any BoardPort, context: String) {
        let item = try await board.item(reference)
        guard let binding = item.binding, releasedColumns.contains(item.column) else { return (board, "") }
        let receipt = await Task.detached { inbox.externalReceipt(id: binding.delegationID) }.value
        guard isReleased(binding, openSessions: openSessions, receipt: receipt) else {
            throw Held()
        }
        let (desk, native) = await decisions(on: binding.delegationID, in: inbox)
        return (Board(board: board, released: binding), section(binding.delegationID, desk: desk, native: native))
    }

    /// The lead's newest decision on this delegation: from `cockpit_lead_decision` (desk receipt `done`, so
    /// the app checked the deciding session is the project's lead), else from the native handback of a
    /// worker with a Goal.
    static func decisions(
        on delegationID: String, in inbox: DelegationInbox,
    ) async -> (desk: InboxLeadDecision?, native: LeadHandbackDecision?) {
        let desk = await Task.detached {
            CockpitBoardLeadDecisions.receipts(in: inbox)
                .filter { $0.phase == .done && $0.request.leadDecision?.delegationID == delegationID }
                .max { $0.request.createdAt < $1.request.createdAt }?.request.leadDecision
        }.value
        let observation = desk == nil ? try? await inbox.completionObservation() : nil
        let native = observation.flatMap { CockpitBoardDelegationFacts.handback(delegationID, in: $0) }?.decisions.last
        return (desk, native)
    }

    /// "" without a decision; the desk decision wins over the native one.
    static func section(_ delegationID: String, desk: InboxLeadDecision?, native: LeadHandbackDecision?) -> String {
        guard let outcome = desk?.outcome ?? native?.outcome else { return "" }
        let lines = [
            "", "", "## Lead-Entscheidung zur vorigen Runde", "Delegation \(delegationID): \(outcome.rawValue)",
            "Grund: \(desk?.reason ?? native?.reason ?? "")",
            "Nächster Schritt: \(desk?.nextAction ?? native?.nextAction ?? "")",
        ]
        return (lines + (desk?.evidence ?? native?.evidence ?? []).map { "- \($0)" }).joined(separator: "\n")
    }
}

extension CockpitBoardStart {
    nonisolated static var unstartable: String {
        String(localized: "Nur ein Issue in „Bereit“ ohne laufende Bindung lässt sich starten.", bundle: .main)
    }
}
