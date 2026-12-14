import BoardFeature
import CockpitInboxFeature
import CompanionAPI
import CoreDomain
import CryptoKit
import Foundation

/// "Wartet auf dich" rows that come from the board (items in "Wartet auf dich" and "Bitte prüfen"),
/// mirrored as companion questions so the iPhone rings once for each of them (AC-O3). Session questions
/// and decisions already travel as `CompanionQuestion` through the question center; only board items
/// had no note. The identity names the occurrence: the same item back in "Bitte prüfen" after a
/// correction (new candidate, delivery or round) is a new occurrence and rings again, a re-read of the
/// same state is not (the iPhone dedups by question ID and `askedAt`).
enum CockpitBoardWaitingQuestions {
    static let idPrefix = CompanionQuestion.boardQuestionPrefix

    /// The mirrored question IDs of the board's waiting items.
    static func ids(_ entries: [BoardOverviewEntry], excludingStopped stopped: Set<String> = []) -> Set<String> {
        Set(waiting(entries, excludingStopped: stopped).map(questionID))
    }

    /// `firstSeen` gives an occurrence its stable time (`CockpitCompanion.askedAt`).
    static func questions(
        _ entries: [BoardOverviewEntry], excludingStopped stopped: Set<String> = [],
        firstSeen: (String) -> Date,
    ) -> [CompanionQuestion] {
        waiting(entries, excludingStopped: stopped).map { entry in
            let id = questionID(entry)
            let item = entry.item
            // Route `macOnly`: older iPhones and Macs only open the Cockpit; no answer is typed into a session.
            var question = CompanionQuestion(
                questionID: id, sessionID: sessionID(of: item), project: entry.project, text: item.title,
                route: .macOnly, askedAt: firstSeen(id), isTimeSensitive: false,
            )
            question.boardIssue = item.reference.text
            question.offersBoardVerdict = item.column == .bittePruefen ? true : nil
            return question
        }
    }

    /// The same items as entries of `cockpit_inbox_decisions` (TC#179): the Mac lists what the web and the
    /// iPhone list. Keyed by the mirrored question ID; nothing to answer there (the verdict and the board
    /// have their own ways), no session (a worker must not take a ticket for its own question).
    static func decisionEntries(
        _ entries: [BoardOverviewEntry], excludingStopped stopped: Set<String> = [],
        firstSeen: (String) -> Date,
    ) -> [InboxDecisionEntry] {
        waiting(entries, excludingStopped: stopped).map { entry in
            let id = questionID(entry), item = entry.item
            let title = item.column == .bittePruefen ? "Bitte prüfen · \(entry.project)"
                : "Ticket wartet auf dich · \(entry.project)"
            return InboxDecisionEntry(
                eventID: id, kind: InboxOpenSet.boardKind, status: "waiting", title: title,
                body: "\(item.reference.text): \(item.title)", sessionID: nil, projectID: nil, eventRevision: 0,
                groupedCount: nil, updatedAt: firstSeen(id), answerable: false,
            )
        }
    }

    /// Waiting board entries of active projects; projects stopped by the user stay on `/tickets` only (TC#320).
    static func waiting(
        _ entries: [BoardOverviewEntry],
        excludingStopped stopped: Set<String>,
    ) -> [BoardOverviewEntry] {
        let waiting = BoardOverview.waitingForUser(entries)
        guard !stopped.isEmpty else { return waiting }
        return waiting.filter { entry in
            !stopped.contains(entry.project.lowercased())
                && !stopped.contains(entry.item.reference.repository.lowercased())
        }
    }

    /// Reference and the state that makes an occurrence; no issue words, only what changes it.
    static func questionID(_ entry: BoardOverviewEntry) -> String {
        let item = entry.item
        let state = [
            item.column.rawValue, item.candidate ?? "", item.deliveredIn ?? "", "\(item.reviewRound)",
            item.isReopened ? "reopened" : "",
        ].joined(separator: "|")
        return "\(idPrefix)\(item.reference.text):\(CockpitNotificationLedger.digest(state))"
    }

    /// The bound session, else a stable ID of the issue, so a note never lands in another session's thread.
    static func sessionID(of item: BoardItem) -> UUID {
        if let bound = item.binding.flatMap({ UUID(uuidString: $0.sessionID) }) {
            return bound
        }
        return stableUUID(item.reference.text)
    }

    /// A UUID derived from text (first 16 bytes of its SHA-256): the same text gives the same ID.
    static func stableUUID(_ text: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        ))
    }
}
