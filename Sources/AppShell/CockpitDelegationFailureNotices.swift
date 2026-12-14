import CoreDomain
import Foundation

/// A delegation that finally does not start tells the user too, not only the session that asked:
/// the requester's lead wrote that nothing ran and the user never saw it (13.10.: "ich hätte das
/// jetzt gar nicht mitbekommen"). It is one card per delegation ID in the question list, and so a
/// banner and an iPhone entry; an answer types into the requesting session like its own question.
/// The card goes once the same delegation starts after all, its session is gone, the user answered
/// it, or after `lifetime`. Withdrawn, superseded or user-declined delegations never raise one. A card
/// is bound to the requester's account, history account, thread and project: a tile resumed into
/// another conversation keeps its ID, and a reply must not reach that other thread.
@MainActor
enum CockpitDelegationFailureNotices {
    struct Notice: Equatable {
        let id: String
        let requester: SessionID
        let project: String
        let reason: String
        let postedAt: Date
        let binding: String
    }

    static var open: [String: Notice] = [:]
    /// Each delegation raises its card once per app run, even after it went.
    static var raised = Set<String>()
    static let lifetime: TimeInterval = 12 * 60 * 60

    static func raise(_ notice: Notice) {
        guard raised.insert(notice.id).inserted else { return }
        open[notice.id] = notice
    }

    static func withdraw(_ id: String) {
        open[id] = nil
    }

    /// Notices still due: their session still has the binding it asked with, and they are younger
    /// than `lifetime`.
    static func current(bindings: [SessionID: String], now: Date) -> [Notice] {
        open = open.filter {
            bindings[$0.value.requester] == $0.value.binding && now.timeIntervalSince($0.value.postedAt) < lifetime
        }
        return open.values.sorted { $0.postedAt < $1.postedAt }
    }

    static func binding(of session: WorkspaceSession) -> String {
        [
            session.accountID.rawValue.uuidString, session.effectiveHistoryAccountID.rawValue.uuidString,
            session.threadID ?? "-", session.projectID.rawValue.uuidString,
        ].joined(separator: "|")
    }

    /// Project, ID, reason and the next step. YOLO skips the card by its origin; without a question
    /// mark it does not read as a question to the word lists either.
    static func text(_ notice: Notice) -> String {
        let reason = notice.reason.replacingOccurrences(of: "?", with: ".")
        return String(
            localized: """
            Delegation \(notice.id) in \(notice.project) startet nicht. Grund: \(reason)
            Nächster Schritt: Die Session hat die Absage erhalten. Antworte hier, wie sie weitermacht: selbst \
            erledigen, anders einreichen oder lassen.
            """,
            bundle: .main,
        )
    }
}

extension CockpitRootView {
    /// A lead's own refused delegation raises no card: it has the refusal and decides itself. The
    /// user got "selbst erledigen, anders einreichen oder lassen" for vsmBooking's own overlap
    /// (24.10.2026). Another session's refusal still shows, since nobody else may learn of it.
    func raiseDelegationFailureNotice(_ id: String, requester: SessionID, reason: String, now: Date = Date()) {
        guard let session = workspaceSessions.first(where: { $0.id == requester }),
              orchestration?.projectLead(for: session.projectID)?.sessionID != requester else { return }
        CockpitDelegationFailureNotices.raise(.init(
            id: id, requester: requester, project: session.project, reason: reason, postedAt: now,
            binding: CockpitDelegationFailureNotices.binding(of: session),
        ))
    }

    /// The cards of the delegations that did not start; an answered one is done for good.
    func delegationFailureQuestions(now: Date = Date()) -> [CockpitQuestion] {
        let pairs = workspaceSessions.map { ($0.id, CockpitDelegationFailureNotices.binding(of: $0)) }
        let bindings = Dictionary(pairs) { first, _ in first }
        return CockpitDelegationFailureNotices.current(bindings: bindings, now: now).compactMap { notice in
            var question = CockpitQuestion(
                sessionID: notice.requester, project: notice.project,
                question: CockpitDelegationFailureNotices.text(notice), route: .terminal,
            )
            question.askedAt = notice.postedAt
            question.origin = .delegation
            guard !questionCenter.wasAnswered(question, now: now) else {
                CockpitDelegationFailureNotices.withdraw(notice.id)
                return nil
            }
            return question
        }
    }
}
