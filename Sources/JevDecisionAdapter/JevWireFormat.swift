import CoreDomain
import Foundation

/// Request and response shapes of `POST https://openrouter.ai/api/alpha/decisions`.
enum JevWireFormat {
    /// Caps per state field in characters; irrelevant context lowers accuracy and leaves the machine.
    static let fieldLimits = (goal: 1200, screenTail: 2000, lastMessage: 1200, contract: 1500)

    static func body(model: String, state: DecisionState, questions: [DecisionQuestion]) throws -> Data {
        var stateObject: [String: String] = [
            "goal": tail(state.goal, fieldLimits.goal, keepEnd: false),
            "screen_tail": tail(state.screenTail, fieldLimits.screenTail, keepEnd: true),
        ]
        if !state.lastMessage.isEmpty {
            stateObject["last_message"] = tail(state.lastMessage, fieldLimits.lastMessage, keepEnd: true)
        }
        if let contract = state.contract, !contract.isEmpty {
            stateObject["contract"] = tail(contract, fieldLimits.contract, keepEnd: false)
        }
        var questionObject: [String: Any] = [:]
        for question in questions {
            questionObject[question.name] = encode(question)
        }
        let root: [String: Any] = ["model": model, "state": stateObject, "questions": questionObject]
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    static func tail(_ text: String, _ limit: Int, keepEnd: Bool) -> String {
        guard text.count > limit else { return text }
        return keepEnd ? String(text.suffix(limit)) : String(text.prefix(limit))
    }

    private static func encode(_ question: DecisionQuestion) -> [String: Any] {
        switch question.kind {
        case let .choice(criteria):
            var map: [String: String] = [:]
            for entry in criteria {
                map[entry.key] = entry.description
            }
            return ["type": "choice", "instructions": question.instructions, "criteria": map]
        case let .score(levels):
            return ["type": "score", "instructions": question.instructions, "criteria": levels]
        case .noul:
            return ["type": "noul", "instructions": question.instructions]
        }
    }

    static func decode(_ data: Data, questions: [DecisionQuestion], latency: TimeInterval) throws
        -> DecisionAnswers {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answers = root["answers"] as? [String: Any]
        else { throw DecisionServiceError.invalidResponse("answers") }
        var result: [String: DecisionAnswer] = [:]
        for question in questions {
            guard let raw = answers[question.name] as? [String: Any],
                  let answer = answer(raw, kind: question.kind)
            else { throw DecisionServiceError.invalidResponse(question.name) }
            result[question.name] = answer
        }
        let usage = root["usage"] as? [String: Any]
        let cost = (usage?["cost"] as? NSNumber)?.doubleValue ?? 0
        let model = root["model"] as? String ?? ""
        return DecisionAnswers(answers: result, costUSD: cost, model: model, latency: latency)
    }

    private static func answer(_ raw: [String: Any], kind: DecisionQuestionKind) -> DecisionAnswer? {
        switch kind {
        case .choice:
            guard let choice = raw["choice"] as? String else { return nil }
            let probabilities = raw["probabilities"] as? [String: Any]
            let probability = (probabilities?[choice] as? NSNumber)?.doubleValue ?? 0
            let confidence = (raw["confidence"] as? NSNumber)?.doubleValue ?? 0
            return DecisionAnswer(choice: choice, probability: probability, confidence: confidence)
        case let .score(levels):
            guard let probabilities = raw["probabilities"] as? [String: Any] else { return nil }
            let best = probabilities.compactMap { key, value -> (Int, Double)? in
                guard let index = Int(key), let number = value as? NSNumber else { return nil }
                return (index, number.doubleValue)
            }.max { $0.1 < $1.1 }
            guard let best, levels.indices.contains(best.0) else { return nil }
            let confidence = (raw["confidence"] as? NSNumber)?.doubleValue ?? 0
            return DecisionAnswer(choice: levels[best.0], probability: best.1, confidence: confidence)
        case .noul:
            guard let value = (raw["noul"] as? NSNumber)?.doubleValue, (0 ... 1).contains(value) else {
                return nil
            }
            return DecisionAnswer(choice: nil, probability: value, confidence: max(value, 1 - value))
        }
    }
}
