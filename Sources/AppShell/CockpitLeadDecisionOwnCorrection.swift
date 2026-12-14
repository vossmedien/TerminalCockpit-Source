import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#421: a `changesRequested` on the lead's own text worker was measured and answered `done`, and nothing
/// reached the worker. 11.12.2026, 20:51 UTC: the lead returned f025aa43 (reported `fehler`) with "Korrektur im
/// selben Thread"; the worker heard nothing, its CLI was stopped after the release grace at 21:01, and the lead
/// waited until 22:10. After a successful report the correction now goes to the running worker tile through the
/// instruction queue, and the worker's next `cockpit_report` is the correction round (TC#253). In every other
/// case the receipt says what did not happen and the next step. It stays `done` with that text as its detail
/// (a delivery is named there too): the board reads a decision from `done` receipts only
/// (`CockpitBoardSlotHolders.verdict`, TC#41 briefing).
@MainActor
enum CockpitLeadOwnCorrection {
    enum Step: Equatable {
        /// The worker corrects in its tile: the correction is typed there.
        case deliver
        /// Nothing reaches the worker; the lead reads why and what to do instead.
        case notice(String)
    }

    /// The note of a recorded decision by delegation, until `runInboxActions` writes it on the desk receipt.
    static var notes: [String: String] = [:]

    static func takeNote(_ decision: InboxLeadDecision?) -> String? {
        decision?.delegationID.flatMap { notes.removeValue(forKey: $0) }
    }

    /// The linked text worker a `changesRequested` on a delegation concerns; nil for any other decision. Called
    /// once the decision is recorded, so the caller is that delegation's requester and its project's lead.
    static func worker(
        _ input: InboxLeadDecision, links: CockpitWorkerLinks = .shared,
    ) -> (id: SessionID, link: WorkerLink)? {
        guard input.outcome == .changesRequested, input.workPackageID == nil, let id = input.delegationID,
              let worker = links.worker(for: id), let link = links.links[worker], link.reportsAsText
        else { return nil }
        return (worker, link)
    }

    /// What the recorded decision does for the worker. `outcome`: the report the link carries, nil while none is
    /// marked. A cancelled, failed or timed-out report ended the delegation, and its process ends after the
    /// release grace whatever the lead decides (`CockpitReleasedWorkers.changeRequestHold`, 18.11.2026): that
    /// worker is not woken, the lead continues with a follow-up order. Otherwise only a running tile takes it.
    nonisolated static func step(
        outcome: DelegationOutcome?, running: Bool, delegationID id: String, tile: String,
    ) -> Step {
        if let outcome, outcome != .success {
            return .notice(
                "HINWEIS: Entscheidung verbucht, Worker nicht angestoßen. Sein Bericht „\(outcome.rawValue)“ hat den "
                    + "Auftrag \(id) beendet; der Prozess der Kachel endet nach der Freigabefrist. Weiterarbeit: "
                    + "cockpit_delegate mit continues: \(id) (übernimmt Worktree und Stand).",
            )
        }
        return running ? .deliver : .notice(
            "HINWEIS: Entscheidung verbucht, Worker nicht angestoßen. Die Worker-Kachel \(tile) läuft nicht. "
                + "Entweder die Kachel mit cockpit_session_reopen öffnen und die Korrektur per cockpit_note "
                + "schicken, oder cockpit_delegate mit continues: \(id).",
        )
    }

    /// Told as well, so the lead sends no second copy as a note.
    nonisolated static func delivered(tile: String) -> String {
        "HINWEIS: Korrektur an die Worker-Kachel \(tile) gegeben (Eingabewarteschlange). Der Worker meldet das "
            + "Ergebnis erneut per cockpit_report; keine zusätzliche Notiz nötig."
    }

    nonisolated static func undelivered(tile: String) -> String {
        "HINWEIS: Entscheidung verbucht, Korrektur nicht zugestellt. Die Eingabewarteschlange der Worker-Kachel "
            + "\(tile) nahm sie nicht an. Sie per cockpit_note an den Worker geben."
    }
}

extension CockpitRootView {
    /// Types the correction into the lead's own running text worker and leaves what happened for the desk receipt.
    func wakeOwnCorrectedWorker(_ input: InboxLeadDecision, worker: SessionID, link: WorkerLink) async {
        let (id, tile) = (link.delegationID, worker.rawValue.uuidString)
        let session = workspaceSessions.first { $0.id == worker }
        let step = CockpitLeadOwnCorrection.step(
            outcome: link.reported ? link.outcome : nil,
            running: session != nil && runtimeStore.runtime(for: worker)?.lifecycle.isRunning == true,
            delegationID: id, tile: tile,
        )
        switch step {
        case let .notice(text):
            CockpitLeadOwnCorrection.notes[id] = text
        case .deliver:
            var sent = false
            if let session {
                sent = await deliverLeadCorrection(input, of: id, to: session, ownWorker: true)
            }
            CockpitLeadOwnCorrection.notes[id] = sent ? CockpitLeadOwnCorrection.delivered(tile: tile)
                : CockpitLeadOwnCorrection.undelivered(tile: tile)
        }
    }
}
