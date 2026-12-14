import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation

extension LeadHandbackReceipt {
    /// A reused delegation ID alone cannot move a delivery across workers.
    func matchesBoardWorker(_ receipt: ExternalDelegationReceipt?) -> Bool {
        guard let receipt, receipt.id == delegationID, let session = receipt.sessionID else { return false }
        return origin.identity.sessionID.rawValue.uuidString.caseInsensitiveCompare(session) == .orderedSame
            && CockpitBoardDelegationFacts.isCommit(sourceRevision)
    }
}

/// TC#196, part 2: the watch state per repository (`BoardLeadWatchState`), kept in the Cockpit defaults so a
/// restart neither wakes a lead again before its pause nor loses the count of wakes without activity.
/// Unreadable reads empty.
enum CockpitBoardLeadWatch {
    static let stateKey = "board.leadWatch.state"

    static func load(_ defaults: UserDefaults = .cockpit) -> [String: BoardLeadWatchState] {
        defaults.data(forKey: stateKey)
            .flatMap { try? JSONDecoder().decode([String: BoardLeadWatchState].self, from: $0) } ?? [:]
    }

    static func save(_ states: [String: BoardLeadWatchState], _ defaults: UserDefaults = .cockpit) {
        defaults.set(try? JSONEncoder().encode(states), forKey: stateKey)
    }

    /// The project's delegations and lead decisions as one marker: a new delegation, a worker's report or a
    /// lead's acceptance of a text report changes it, and so does a worker the lead closed. A decision on a
    /// native handback moves its ticket on the board, which the watch sees as a move.
    static func activity(of project: ProjectID, links: [SessionID: WorkerLink]) -> String {
        links.values.filter { $0.projectID == project }
            .map { "\($0.delegationID):\($0.reported ? 1 : 0):\($0.accepted == true ? 1 : 0)" }
            .sorted().joined(separator: ",")
    }

    static func hasRunningWorker(
        repositories: Set<String>, project: ProjectID, items: [BoardItem], open: Set<String>,
        links: [SessionID: WorkerLink], externalLinks: [SessionID: ExternalWorkerLink],
    ) -> Bool {
        let linked = links.contains { worker, link in
            link.projectID == project && !link.reported && open.contains(worker.rawValue.uuidString.lowercased())
        }
        let external = externalLinks.contains { worker, link in
            link.projectID == project && open.contains(worker.rawValue.uuidString.lowercased())
        }
        return linked || external || items.contains { item in
            repositories.contains(item.reference.repository.lowercased()) && item.column == .inArbeit
                && item.binding.map { open.contains($0.sessionID.lowercased()) } == true
        }
    }
}

extension CockpitBoardPulse {
    /// A later desk decision can withdraw acceptance without changing the GitHub item revision.
    struct VerdictIndex: Sendable {
        private var tickets: [Int: [String]] = [:]
        private var delegations: [String: [String]] = [:]

        init(_ receipts: [InboxActionReceipt]) {
            for receipt in receipts where receipt.phase == .done && receipt.request.action == .leadDecision {
                guard let decision = receipt.request.leadDecision else { continue }
                if decision.isTicketVerdict, let issue = decision.boardIssue {
                    tickets[issue, default: []].append(receipt.request.id)
                } else if let id = decision.delegationID {
                    delegations[id, default: []].append(receipt.request.id)
                }
            }
        }

        func ids(for item: BoardItem) -> [String] {
            let ticket = tickets[item.reference.number] ?? []
            let bound = item.binding.flatMap { delegations[$0.delegationID] } ?? []
            return (ticket + bound).sorted()
        }
    }

    /// A worker can report another commit or move sessions without editing the board or the lead verdicts.
    struct WorkerProof: Hashable, Sendable {
        let session: String
        let commit: String?
        let handback: String?
    }

    nonisolated static func workerProofs(
        _ bindings: [BoardWorkBinding], inbox: DelegationInbox,
    ) async -> [String: WorkerProof] {
        guard !bindings.isEmpty, let handbacks = try? await inbox.latestLeadHandbacks() else { return [:] }
        var workers: [String: WorkerProof] = [:]
        for id in Set(bindings.map(\.delegationID)) {
            guard let receipt = inbox.cachedExternalReceipt(id: id), receipt.id == id,
                  let session = receipt.sessionID,
                  handbacks[id]?.matchesBoardWorker(receipt) != false else { continue }
            workers[id] = WorkerProof(
                session: session.lowercased(), commit: receipt.workerCommit, handback: handbacks[id]?.sourceRevision,
            )
        }
        return workers
    }

    /// Binding history survives a lead's acceptance. Pending claims still block during a board refresh.
    static func activeReservations(inbox: DelegationInbox) async -> [BoardLeadReservation] {
        let bindings = CockpitBoardLeadBindings.shared
        let reservations = bindings.book.entries.filter { $0.acceptance != nil }
        let ids = Set(reservations.map(\.delegationID))
        let settled = await Task.detached(priority: .utility) {
            ids.filter { id in
                guard let receipt = inbox.externalReceipt(id: id) else { return false }
                return settlesAcceptanceReservation(receipt)
            }
        }.value
        // A fresh reservation may have arrived while receipts were being read.
        return bindings.book.entries.filter { $0.acceptance != nil && !settled.contains($0.delegationID) }
    }

    /// A reported or newly bound order remains active until the lead decides; a replacement settles it permanently.
    nonisolated static func settlesAcceptanceReservation(_ receipt: ExternalDelegationReceipt) -> Bool {
        receipt.isSuperseded || receipt.cost?.leadDecision == "accepted"
            || [.declined, .failedStart].contains(receipt.state)
    }

    /// The watches' findings for the bound tickets in „In Arbeit“ or „Abnahme“, from their receipts.
    nonisolated static func signals(
        _ items: [BoardItem], inbox: DelegationInbox, now: Date,
    ) -> [BoardPulseSignal] {
        let bound = items.filter { [.inArbeit, .abnahme].contains($0.column) && $0.binding != nil }
        return bound.prefix(receiptsPerPass).compactMap { item in
            guard let binding = item.binding,
                  let receipt = inbox.externalReceipt(id: binding.delegationID) else { return nil }
            let id = binding.delegationID
            if item.column == .inArbeit, let lost = BoardWorkerLoss.reason(CockpitBoardHousekeeping.fact(receipt)) {
                return BoardPulseSignal(
                    reference: item.reference, reason: "Worker verloren: \(lost)",
                    command: "cockpit_delegate ticket=\(item.reference.text)", since: receipt.updatedAt,
                )
            }
            guard let stall = receipt.stallReason(now: now) else { return nil }
            let reason = stall.hasPrefix(CockpitHungWorkers.reasonPrefix) ? stall : "Worker hängt: \(stall)"
            return BoardPulseSignal(
                reference: item.reference, reason: reason,
                command: "cockpit_delegation_status delegation_id=\(id)", since: receipt.updatedAt,
            )
        }
    }
}

extension CockpitRootView {
    /// One pulse pass of the board slot over its listing; the lead watch of the same slot reads its lines.
    func writeBoardPulse(items: [BoardItem], projects: [CockpitBoardProject], now: Date = Date()) async {
        guard let boardID = CockpitBoardComposition.shared.evidenceBoardID else { return }
        let inbox = DelegationInbox.standard
        let open = Set(openSessions().map { $0.id.rawValue.uuidString.lowercased() })
        let signals = await Task.detached(priority: .utility) {
            CockpitBoardPulse.signals(items, inbox: inbox, now: now)
        }.value
        let reservations = await CockpitBoardPulse.activeReservations(inbox: inbox)
        let deliveries = await CockpitBoardPulse.shared.confirmedDeliveries(
            items, projects: projects, reservations: reservations, boardID: boardID,
        )
        let latest = await CockpitBoardPulse.activeReservations(inbox: inbox)
        guard boardID == CockpitBoardComposition.shared.evidenceBoardID else { return }
        let file = CockpitBoardPulse.shared.update(
            items: items, projects: projects, live: open, signals: signals, now: now,
            threshold: CockpitBoardPulse.threshold(),
            acceptanceReservations: latest, confirmedDeliveries: deliveries,
        )
        guard CockpitBoardPulse.shared.shouldWrite(file, at: now) else { return }
        let url = CockpitBoardPulse.file(of: inbox)
        do {
            try await Task.detached(priority: .utility) { try CockpitBoardPulse.write(file, to: url) }.value
            CockpitBoardPulse.shared.noteWritten(file, at: now)
        } catch {
            CockpitOrchestrationLog.logger.error("board pulse: \(error.localizedDescription, privacy: .public)")
        }
    }
}
