import Foundation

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
