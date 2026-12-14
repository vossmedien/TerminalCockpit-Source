import CoreDomain
import Foundation

/// Metadata of the original banner action, retained through the existing synchronous callback ABI.
struct CockpitQuestionNotificationBinding: Equatable, Sendable {
    let questionID: String
    let sessionID: SessionID
    let askedAt: TimeInterval?
    let page: String?
    let occurrenceID: String?
    let nativeItemID: String?
    let delegationID: String?

    /// The handler's exact current source. This is not a claim about the account of an old banner,
    /// whose 1257 payload contains no account/history fields.
    struct Source: Equatable {
        let projectID: ProjectID
        let accountID: AccountID
        let historyAccountID: AccountID
        let threadID: String?
        let runtimeID: ObjectIdentifier
        let processIdentifier: Int32
    }

    init?(_ info: [AnyHashable: Any]) {
        guard let id = info[CockpitQuestionNotifications.questionKey] as? String,
              let session = info[CockpitQuestionNotifications.sessionKey] as? String,
              let uuid = UUID(uuidString: session), id.hasPrefix(uuid.uuidString + "|"),
              id.utf8.count <= 96 * 1024 else { return nil }
        questionID = id
        sessionID = SessionID(rawValue: uuid)
        if let value = info[CockpitQuestionNotifications.instanceKey] {
            guard let seconds = value as? Double, seconds.isFinite else { return nil }
            askedAt = seconds
        } else {
            askedAt = nil
        }
        page = info["pageKey"] as? String
        occurrenceID = info["occurrenceID"] as? String
        nativeItemID = info["nativeQuestionItemID"] as? String
        delegationID = info["delegationID"] as? String
    }

    func matchesCallback(questionID: String, page: String?) -> Bool {
        self.questionID == questionID && self.page == page
    }

    @MainActor
    func resolve(
        source: Source, current: Source?, using lookup: (String) -> CockpitQuestion?,
    ) -> CockpitQuestion? {
        guard source == current, let question = lookup(questionID), matches(question) else { return nil }
        return question
    }

    @MainActor
    func matches(_ question: CockpitQuestion) -> Bool {
        guard sessionID == question.sessionID, questionID == question.id else { return false }
        if case let .codexAsync(itemID) = question.route {
            // The legacy ID already binds thread/turn/call/index; observation time may change.
            guard let nativeID = question.occurrenceID,
                  questionID == sessionID.rawValue.uuidString + "|" + nativeID,
                  occurrenceID == nil || occurrenceID == nativeID,
                  nativeItemID == nil || nativeItemID == itemID else { return false }
        } else if case let .delegation(id) = question.route {
            guard delegationID == id else { return false }
        } else {
            guard let askedAt, askedAt == question.askedAt?.timeIntervalSince1970,
                  occurrenceID == nil || occurrenceID == question.occurrenceID else { return false }
        }
        let currentPage = question.apiQuestionPageKey
            ?? (question.choices.isEmpty ? nil : CockpitQuestionChoiceNotifications.pageKey(of: question))
        return page == currentPage
    }
}
