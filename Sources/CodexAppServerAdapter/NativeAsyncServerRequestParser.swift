import CodexAPI
import Foundation

/// Validates one live server request before it can enter the bound question projection.
enum NativeAsyncServerRequestParser {
    static func parse(
        params: [String: Any], threadID: String, now: Date,
    ) -> NativeAsyncQuestionProjection.LiveServerRequest? {
        guard params["threadId"] as? String == threadID,
              params["isBlocking"] as? Bool == false,
              let turnID = params["turnId"] as? String, !turnID.isEmpty,
              let itemID = params["itemId"] as? String, !itemID.isEmpty,
              let questions = params["questions"] as? [[String: Any]],
              !questions.isEmpty, questions.count <= 64
        else { return nil }
        let questionIDs = Set(questions.compactMap { $0["id"] as? String })
        guard questionIDs.count == questions.count else { return nil }
        let occurrences = questions.indices.compactMap { index -> CodexAsyncQuestionOccurrence? in
            let question = questions[index]
            let options: [[String: Any]]
            // The native schema types `options` as `array|null`; null means no options.
            if let value = question["options"], !(value is NSNull) {
                guard let parsed = value as? [[String: Any]] else { return nil }
                options = parsed
            } else {
                options = []
            }
            guard let identifier = question["id"] as? String, !identifier.isEmpty,
                  let header = question["header"] as? String,
                  let body = question["question"] as? String,
                  !body.isEmpty, header.utf8.count <= 16 * 1024,
                  identifier.utf8.count <= 4096, !identifier.utf8.contains(0),
                  options.count <= CodexAsyncQuestionOccurrence.maximumOptions,
                  options.allSatisfy({ option in
                      ((option["label"] as? String)?.utf8.count ?? Int.max)
                          <= CodexAsyncQuestionOccurrence.maximumOptionBytes
                  })
            else { return nil }
            let title = header.isEmpty ? body : header + "\n\n" + body
            return CodexAsyncQuestionOccurrence(
                threadID: threadID, originatingTurnID: turnID, toolCallID: itemID, questionIndex: index,
                title: title, options: options.compactMap { $0["label"] as? String }, capturedAt: now,
            )
        }
        guard occurrences.count == questions.count else { return nil }
        return .init(occurrences: occurrences, questionIDs: questionIDs)
    }
}
