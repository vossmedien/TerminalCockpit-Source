import Foundation

/// Repeats of the same kind from one session stand as one row with a count (W9, 26.11.2026): three
/// approvals a worker asks in a row are one thing to look at, not three rows that push the others out.
/// The row opens the first; answering it brings the next one up. Nothing is answered for the others.
struct CockpitQuestionGroup: Identifiable, Equatable {
    let first: CockpitQuestion
    let count: Int

    var id: String {
        first.id
    }

    /// Session and cause: how the question reaches the user (route) and where it was read (source).
    static func cause(of question: CockpitQuestion) -> String {
        question.sessionID.rawValue.uuidString + "|" + question.routeName + "|" + question.source.rawValue
    }

    /// In order of first appearance; the count is how many of the same session and cause wait.
    static func groups(_ questions: [CockpitQuestion]) -> [Self] {
        var order: [String] = []
        var members: [String: [CockpitQuestion]] = [:]
        for question in questions {
            let key = cause(of: question)
            if members[key] == nil {
                order.append(key)
            }
            members[key, default: []].append(question)
        }
        return order.compactMap { key in
            members[key].flatMap { list in list.first.map { Self(first: $0, count: list.count) } }
        }
    }
}
