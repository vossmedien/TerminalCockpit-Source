import Foundation

/// Closing a presentation neither answers its native request nor discards an unsent draft.
@MainActor
struct CockpitQuestionPresentationSnoozes {
    private var until: [String: Date] = [:]

    static func key(_ question: CockpitQuestion) -> String {
        let instance = question.occurrenceID.map { "native|" + $0 }
            ?? question.routeName + "|" + question.id + "|" + String(question.askedAt?.timeIntervalSince1970 ?? 0)
        let page = question.dialogOccurrenceKey ?? CockpitQuestionChoiceNotifications.pageKey(of: question)
        return question.sessionID.rawValue.uuidString + "|" + instance + "|" + page
    }

    mutating func hide(_ question: CockpitQuestion, now: Date, duration: TimeInterval) {
        until[Self.key(question)] = now.addingTimeInterval(duration)
    }

    mutating func prune(now: Date) {
        until = until.filter { $0.value > now }
    }

    func contains(_ question: CockpitQuestion, now: Date) -> Bool {
        until[Self.key(question)].map { $0 > now } ?? false
    }
}
