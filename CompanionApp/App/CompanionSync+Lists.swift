import CompanionAPI
import Foundation

enum CompanionInboxFilter: String, CaseIterable, Identifiable {
    case decisions, all, attention, unread, ignored, archived, snoozed, read, resolved

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .decisions: "Entscheidungen"
        case .all: "Alle"
        case .attention: "Wichtig"
        case .unread: "Ungelesen"
        case .archived: "Archiviert"
        case .ignored: "Ignoriert"
        case .snoozed: "Später"
        case .read: "Gelesen"
        case .resolved: "Erledigt"
        }
    }
}

extension CompanionSync {
    var sortedQuestions: [CompanionQuestion] {
        questions.values.sorted { $0.askedAt > $1.askedAt }
    }

    var sortedSessions: [CompanionSessionSnapshot] {
        sessions.values.sorted { ($0.project, $0.title) < ($1.project, $1.title) }
    }

    var sortedChat: [CompanionChatMessage] {
        chat.values.sorted { $0.createdAt < $1.createdAt }
    }

    var canonicalInbox: [CompanionInboxEvent] {
        inbox.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    var sortedInbox: [CompanionInboxEvent] {
        canonicalInbox
    }

    /// Locally hidden question instances whose native source remains open through a quiet inbox event.
    /// The Mac fingerprints only the current native occurrence, never a historical question.
    var quietOpenQuestionIDs: Set<String> {
        let now = Date()
        let fingerprints = Set(inbox.values.lazy.filter { $0.suppressesAttention(at: now) }
            .compactMap(\.questionFingerprint))
        return fingerprints.isEmpty ? [] : CompanionSnoozes.questionIDs(matchingFingerprints: fingerprints)
    }

    func inboxEvents(matching filter: CompanionInboxFilter, now: Date = Date()) -> [CompanionInboxEvent] {
        canonicalInbox.filter { event in
            switch filter {
            case .decisions: event.requiresDecision(at: now)
            case .all: true
            case .attention: event.requiresAttention(at: now)
            case .unread: event.isVisibleUnread(at: now)
            case .archived: event.visibility == "archived"
            case .ignored: event.visibility == "ignored"
            case .snoozed: event.visibility == "normal" && event.snoozedUntil.map { $0 > now } == true
            case .read: event.readAt != nil
            case .resolved: event.isSourceResolved && event.visibility != "archived"
            }
        }
    }
}
