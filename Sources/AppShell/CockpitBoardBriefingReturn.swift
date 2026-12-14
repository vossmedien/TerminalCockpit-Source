import BoardFeature
import CoreDomain
import Foundation
import GitHubBoardAdapter

/// TC#358: the housekeeping pass's briefing check. Each "Bereit" ticket is read once per ready period (keyed like
/// the escalation, `CockpitBoardHousekeeping.escalationKey`); one the delegation's briefing gate refuses goes back
/// to "Briefing" with the gaps on the ticket, and its lead hears of it (`BoardBriefingReturn`). A start refused by
/// the gate clears the key, so the next pass looks again. Stopped projects are left as they are (TC#300).
extension CockpitBoardHousekeeping {
    @MainActor static var briefingChecked: Set<String> = []
    /// Tickets whose body could not be read; they come last, so they never crowd out the others.
    @MainActor static var briefingUnread: Set<String> = []

    /// The tickets one pass reads: not yet checked in their ready period, unreadable ones last, at most
    /// `itemsPerPass`. Keys of tickets no longer candidates are dropped.
    @MainActor static func briefingDue(_ candidates: [BoardItem]) -> [BoardItem] {
        let keys = Set(candidates.map(escalationKey))
        briefingChecked.formIntersection(keys)
        briefingUnread.formIntersection(keys)
        let open = candidates.filter { !briefingChecked.contains(escalationKey($0)) }
        let unread = open.filter { briefingUnread.contains(escalationKey($0)) }
        let readable = open.filter { !briefingUnread.contains(escalationKey($0)) }
        return Array((readable + unread).prefix(itemsPerPass))
    }

    /// The start's briefing gate (`BoardBriefing.refusal`); a refusal clears the ticket's check, so the next
    /// pass reads it again and returns it to "Briefing".
    @MainActor static func briefingRefusal(
        missing: [String], files: [String], item: BoardItem, board: any BoardPort,
    ) async -> String? {
        let refusal = await BoardBriefing.refusal(missing: missing, files: files, on: item.reference, board: board)
        if refusal != nil {
            briefingChecked.remove(escalationKey(item))
        }
        return refusal
    }
}

extension CockpitRootView {
    /// Returns the tickets moved back, which this pass neither starts nor escalates as "Bereit".
    func returnRefusedReadyTickets(items: [BoardItem], adapter: GitHubBoardAdapter) async -> Set<BoardIssueReference> {
        guard !CockpitGlobalStopPolicy.shared.isStopped else { return [] }
        let candidates = items.filter {
            BoardBriefingReturn.checks($0) && !CockpitBoardStart.inFlight.contains($0.reference)
                && !isBoardRepositoryStopped($0.reference.repository)
        }
        let due = CockpitBoardHousekeeping.briefingDue(candidates)
        let workflow = BoardWorkflow(board: adapter)
        var returned: [String: [(reference: BoardIssueReference, gaps: [String])]] = [:]
        for item in due {
            let key = CockpitBoardHousekeeping.escalationKey(item)
            // A failed read is tried again on a later pass, after the readable tickets.
            guard let body = try? await adapter.body(of: item.reference) else {
                CockpitBoardHousekeeping.briefingUnread.insert(key)
                continue
            }
            CockpitBoardHousekeeping.briefingUnread.remove(key)
            CockpitBoardHousekeeping.briefingChecked.insert(key)
            let gaps = BoardBriefingReturn.gaps(in: body)
            guard !gaps.isEmpty else { continue }
            do {
                if try await workflow.returnToBriefing(item.reference, gaps: gaps) != nil {
                    returned[item.reference.repository, default: []].append((item.reference, gaps))
                }
            } catch {
                CockpitBoardHousekeeping.briefingChecked.remove(key) // the move is tried again on the next pass
                CockpitOrchestrationLog.logger
                    .error("board briefing return failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        for (repository, tickets) in returned.sorted(by: { $0.key < $1.key }) {
            let names = tickets.map(\.reference.text).joined(separator: ",")
            CockpitOrchestrationLog.logger.notice("board briefing return: \(names, privacy: .public)")
            await reportBoardEvent(repository: repository, text: BoardBriefingReturn.leadText(tickets))
        }
        return Set(returned.values.flatMap { $0.map(\.reference) })
    }
}
