import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import GitHubBoardAdapter
import OrchestrationFeature

extension CockpitBoardLeadStart {
    /// Multi-ticket wave admission: checks WIP as 1 wave slot, reserves all tickets atomically, validates
    /// every ticket's column/briefing/cause, and rolls back all reservations if any ticket fails.
    static func admitWave(
        _ request: DelegationRequest, issues: [Int], earlier: [BoardLeadReservation] = [], repository: String,
        lead: String?, adapter: GitHubBoardAdapter, board: CockpitBoardLeadView, bindings: CockpitBoardLeadBindings,
    ) async throws {
        let items = board.entries.map(\.item)
        let references = issues.map { number in
            items.first {
                $0.reference.repository.lowercased() == repository.lowercased() && $0.reference.number == number
            }?.reference ?? BoardIssueReference(repository: repository, number: number)
        }
        guard let first = references.first else { return }
        let acceptance = isAcceptance(request, earlier: earlier)
        let continuing = earlier.first?.continuing ?? request.continues
        let rule = Self.rule(.lead(continuing: continuing), acceptance: acceptance)
        try await prepareWaveHolders(references, delegationID: request.id, rule: rule, bindings: bindings)
        let countsWIP = request.dependsOn?.isEmpty != false && !acceptance
        if countsWIP, board.listed {
            try requireSlotsAvailable(
                representative: first, prefix: "Welle (\(first.text)+)", excluded: Set(references.map(\.number)),
                repository: repository, board: board, bindings: bindings,
            )
        }
        let admittedAt = earlier.first?.admittedAt ?? Date()
        let wave = references.map {
            BoardLeadReservation(
                delegationID: request.id, reference: $0, continuing: rule.continuing,
                lead: lead, admittedAt: admittedAt, acceptance: acceptance ? [] : nil,
            )
        }
        try bindings.update { try $0.reserveWave(wave) }
        do {
            try await validateWaveTickets(
                references, rule: rule, delegationID: request.id, countsWIP: countsWIP,
                repository: repository, adapter: adapter, board: board, bindings: bindings,
            )
        } catch {
            if error is BoardTicketRefusal || earlier.isEmpty {
                bindings.update { $0.release(request.id) }
            }
            throw error
        }
    }

    private static func prepareWaveHolders(
        _ references: [BoardIssueReference], delegationID: String, rule: BoardStartRule,
        bindings: CockpitBoardLeadBindings,
    ) async throws {
        for reference in references {
            if CockpitBoardStart.inFlight.contains(where: { BoardLeadReservations.same($0, reference) }) {
                throw BoardTicketRefusal("Ticket \(reference.text) wird gerade per Klick gestartet.")
            }
            await releaseStaleHolders(of: reference, for: delegationID, rule: rule, bindings: bindings)
        }
    }

    private static func validateWaveTickets(
        _ references: [BoardIssueReference], rule: BoardStartRule, delegationID: String, countsWIP: Bool,
        repository: String, adapter: GitHubBoardAdapter, board: CockpitBoardLeadView,
        bindings: CockpitBoardLeadBindings,
    ) async throws {
        for reference in references {
            let (item, body) = try await read(reference, adapter: adapter, openSessions: board.openSessions)
            let rule = await releasingAccepted(rule, item: item, delegationID: delegationID, bindings: bindings)
            if let refusal = rule.refusal(for: item, body: body) {
                throw BoardTicketRefusal(BoardLeadTicket.text(of: refusal, reference: reference))
            }
        }
        if countsWIP, let first = references.first {
            guard board.listed else { throw OrchestrationError.unavailable }
            try requireSlotsAvailable(
                representative: first, prefix: "Welle (\(first.text)+)", excluded: Set(references.map(\.number)),
                repository: repository, board: board, bindings: bindings,
            )
        }
    }

    /// In work, unmirrored reservations and in-flight starts; project-limit refusals name them (TC#201, TC#312).
    static func requireWIPLimit(
        _ reference: BoardIssueReference, repository: String, board: CockpitBoardLeadView,
        bindings: CockpitBoardLeadBindings, inFlight: Set<BoardIssueReference> = CockpitBoardStart.inFlight,
    ) throws {
        try requireSlotsAvailable(
            representative: reference, prefix: "Ticket \(reference.text)", excluded: [reference.number],
            repository: repository, board: board, bindings: bindings, inFlight: inFlight,
        )
    }

    static func requireSlotsAvailable(
        representative: BoardIssueReference, prefix: String, excluded: Set<Int>, repository: String,
        board: CockpitBoardLeadView, bindings: CockpitBoardLeadBindings,
        inFlight: Set<BoardIssueReference> = CockpitBoardStart.inFlight,
    ) throws {
        let slots = BoardWIPLimits.countedSlots(
            repository: repository, excluding: excluded, items: board.entries.map(\.item),
            reservations: bindings.book, inFlight: inFlight, snapshotAt: board.fetchedAt,
            idle: CockpitBoardSlotHolders.idle,
        )
        let limit = board.limits.limit(forRepository: repository)
        switch BoardWIPLimits.decide(inProgressInProject: slots, projectLimit: limit) {
        case .start: break
        case .wait(.projectLimit):
            let tickets = BoardWIPLimits.countedTickets(
                repository: repository, excluding: representative, items: board.entries.map(\.item),
                reservations: bindings.book, inFlight: inFlight, snapshotAt: board.fetchedAt,
                idle: CockpitBoardSlotHolders.idle,
            ).filter { !excluded.contains($0) }
            let text = BoardWIPLimits.projectLimitText(limit: limit, tickets: tickets)
            throw BoardTicketRefusal("\(prefix): " + text)
        case let .wait(reason):
            throw BoardTicketRefusal("\(prefix): " + reason.text)
        }
    }
}
