import AutomationDomain
import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import InboxFeature
import Observation

/// The `Q<n>` and blocking impact of each question the inbox lists (TC#226 / TC#235): set when the
/// decisions are written (`publishInboxDecisions`), read by card headers, the popup stack and `InboxView`.
@MainActor @Observable
final class CockpitQuestionShortIDs {
    /// State that the persisted Inbox page does not carry for rows beyond the published snapshot.
    /// It comes from the same inbox pass that writes the snapshot, so an old waiting event cannot
    /// regain attention merely because it is shown by a search or a later page.
    struct UnpublishedEligibility: Equatable {
        let answerableQuestionEventIDs: Set<String>
        let yoloHeldEventIDs: Set<String>
        let stoppedProjectIDs: Set<ProjectID>
        let stoppedSessionIDs: Set<SessionID>
        let requiresAnswerableQuestions: Bool
        var presentationSnoozedUntil: [String: Date] = [:]

        func allows(_ item: InboxItem, now: Date) -> Bool {
            let expiredDelivery = item.id.hasPrefix("external-note-failed|")
                && item.event.body.contains("NOTE_DELIVERY_EXPIRED")
            let snoozedOnMac = presentationSnoozedUntil[item.id].map { $0 > now } == true
            guard item.event.status == .waiting, !item.disposition.suppressesAttention(at: now),
                  !yoloHeldEventIDs.contains(item.id), !expiredDelivery, !snoozedOnMac
            else { return false }
            if let projectID = item.event.source.projectID,
               stoppedProjectIDs.contains(projectID) {
                return false
            }
            if let sessionID = item.event.source.sessionID,
               stoppedSessionIDs.contains(sessionID) {
                return false
            }
            return item.event.kind != .question || !requiresAnswerableQuestions
                || answerableQuestionEventIDs.contains(item.id)
        }
    }

    static let shared = CockpitQuestionShortIDs()
    /// Gives each listed entry its `Q<n>` before the list is written.
    static let ledger = InboxShortNumberLedger(desk: InboxDecisionDesk(inbox: .standard))
    private(set) var labels: [String: String] = [:]
    /// Each tile's open `Q<n>`, lowest number first, for the tile header (`SessionQuestionShortIDBadge`).
    private(set) var sessionLabels: [SessionID: [String]] = [:]
    private(set) var eventLabels: [String: String] = [:]
    private(set) var eventBlockedCounts: [String: Int] = [:]
    private(set) var questionBlockedCounts: [String: Int] = [:]
    private(set) var waitingCount = 0
    /// Entries the published decision snapshot explicitly suppresses. IDs absent from that
    /// snapshot can still be valid on a later Inbox page or in a search result.
    private var attentionSuppressedEventIDs: Set<String>?
    /// Current scope and answerability information for rows absent from that snapshot.
    private var unpublishedEligibility: UnpublishedEligibility?

    func label(for questionID: String) -> String? {
        labels[questionID]
    }

    func labels(for sessionID: SessionID) -> [String] {
        sessionLabels[sessionID] ?? []
    }

    func blockedCount(for questionID: String) -> Int {
        questionBlockedCounts[questionID] ?? 0
    }

    /// Sorts open questions descending by blocking impact, keeping original order on equal impact.
    func sorted(_ questions: [CockpitQuestion]) -> [CockpitQuestion] {
        questions.enumerated().sorted { lhs, rhs in
            let left = blockedCount(for: lhs.element.id)
            let right = blockedCount(for: rhs.element.id)
            return left != right ? left > right : lhs.offset < rhs.offset
        }.map(\.element)
    }

    func inboxDecisionOverlay(for items: [InboxItem], now: Date = Date()) -> InboxDecisionOverlay {
        let visibleWaiting = attentionSuppressedEventIDs.map { ids in
            items.count { item in
                !ids.contains(item.id) && (unpublishedEligibility?.allows(item, now: now)
                    ?? (item.event.status == .waiting && !item.disposition.suppressesAttention(at: now)))
            }
        }
        return InboxDecisionOverlay(
            shortIDs: eventLabels,
            blockedCounts: eventBlockedCounts,
            // The Inbox header counts its current page. The decision snapshot only tells it which
            // rows are explicitly suppressed, so a later page or search result is never lost (#320).
            waitingCount: visibleWaiting,
        )
    }

    /// A question's entry is its inbox event or, without one, its tile dialog (`CockpitInboxTileDialog`).
    func update(
        _ entries: [InboxDecisionEntry], questions: [CockpitQuestion], now: Date = Date(),
        unpublishedEligibility: UnpublishedEligibility? = nil,
        eventID: (CockpitQuestion) -> String?,
    ) {
        let numbers = Dictionary(
            entries.compactMap { entry in entry.shortID.map { (entry.eventID, $0) } },
            uniquingKeysWith: { first, _ in first },
        )
        let impacts = Dictionary(
            entries.compactMap { entry in entry.blockedCount.map { (entry.eventID, $0) } },
            uniquingKeysWith: { first, _ in first },
        )
        var nextLabels: [String: String] = [:]
        var nextImpacts: [String: Int] = [:]
        for question in questions {
            let tile = CockpitInboxTileDialog.eventPrefix + CockpitInboxTileDialog.Kind.question.rawValue + "|"
                + question.id
            let resolvedEvent = eventID(question)
            if let label = resolvedEvent.flatMap({ numbers[$0] }) ?? numbers[tile] {
                nextLabels[question.id] = label
            }
            if let impact = resolvedEvent.flatMap({ impacts[$0] }) ?? impacts[tile] {
                nextImpacts[question.id] = impact
            }
        }
        updateAttention(entries, now: now)
        if self.unpublishedEligibility != unpublishedEligibility {
            self.unpublishedEligibility = unpublishedEligibility
        }
        if nextLabels != labels {
            labels = nextLabels
        }
        if case let next = Self.bySession(questions, labels: nextLabels), next != sessionLabels {
            sessionLabels = next
        }
        if numbers != eventLabels {
            eventLabels = numbers
        }
        if impacts != eventBlockedCounts {
            eventBlockedCounts = impacts
        }
        if nextImpacts != questionBlockedCounts {
            questionBlockedCounts = nextImpacts
        }
    }

    private func updateAttention(_ entries: [InboxDecisionEntry], now: Date) {
        let nextWaiting = InboxImpact.waitingCount(entries, now: now)
        let visibleWaiting = Set(InboxOpenSet.visible(entries, now: now)
            .filter { $0.status == "waiting" }
            .map(\.eventID))
        let nextSuppressed: Set<String> = Set(entries.map(\.eventID)).subtracting(visibleWaiting)
        if nextWaiting != waitingCount {
            waitingCount = nextWaiting
        }
        if nextSuppressed != attentionSuppressedEventIDs {
            attentionSuppressedEventIDs = nextSuppressed
        }
    }
}

extension CockpitQuestionShortIDs {
    /// Groups the numbered questions by tile, each list unique and sorted by its number.
    static func bySession(_ questions: [CockpitQuestion], labels: [String: String]) -> [SessionID: [String]] {
        var grouped: [SessionID: Set<String>] = [:]
        for question in questions {
            if let label = labels[question.id] {
                grouped[question.sessionID, default: []].insert(label)
            }
        }
        return grouped.mapValues { set in
            set.sorted { (number($0) ?? .max, $0) < (number($1) ?? .max, $1) }
        }
    }

    private static func number(_ label: String) -> Int? {
        Int(label.dropFirst())
    }
}

extension CockpitRootView {
    /// Builds the pure work-graph context for `InboxImpact` from delegations, board items and work packages.
    func inboxImpactContext() async -> InboxImpactContext {
        let receipts = await Task.detached(priority: .utility) {
            DelegationInbox.standard.recentReceipts(limit: 200)
        }.value
        let reservations = CockpitBoardLeadBindings.shared.book
        let boardTickets = CockpitBoardOverviewSource.shared.entries.map { entry in
            let reserved = reservations.entries.last {
                $0.boundAt == nil && BoardLeadReservations.same($0.reference, entry.item.reference)
            }?.delegationID
            return InboxImpactContext.BoardTicketLink(
                issueID: entry.item.reference.text,
                delegationID: entry.item.binding?.delegationID ?? reserved,
                sessionID: entry.item.binding?.sessionID,
                isOpen: !entry.item.column.isDone,
            )
        }
        let packages = InboxImpactContext.WorkPackageLink.from(orchestration?.state.workPackages ?? [])
        return InboxImpactContext(
            delegations: InboxImpactContext.DelegationLink.from(receipts),
            boardTickets: boardTickets,
            workPackages: packages,
        )
    }

    /// The open set numbered with `Q<n>`, scored and sorted by blocking impact (`publishInboxDecisions`).
    func numberedInboxEntries(
        _ entries: [InboxDecisionEntry], impact: InboxImpactContext? = nil, now: Date,
        unpublishedEligibility: CockpitQuestionShortIDs.UnpublishedEligibility? = nil,
    ) async -> [InboxDecisionEntry] {
        let context: InboxImpactContext = if let impact {
            impact
        } else {
            await inboxImpactContext()
        }
        let numbered = await CockpitQuestionShortIDs.ledger.number(entries, now: now)
        let prioritized = InboxImpact.prioritized(numbered, in: context)
        CockpitQuestionShortIDs.shared
            .update(
                prioritized, questions: questionCenter.desk + questionCenter.shownOrSnoozed, now: now,
                unpublishedEligibility: unpublishedEligibility,
            ) {
                inboxQuestionOccurrence($0).map(CockpitInboxProjection.questionEventID)
            }
        return prioritized
    }
}
