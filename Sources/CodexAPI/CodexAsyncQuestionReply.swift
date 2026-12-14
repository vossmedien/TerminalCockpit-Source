import Foundation

public extension CodexAsyncQuestionOccurrence {
    /// A native async reply is a user message bound to one exact question item, never a
    /// blocking app-server callback or a terminal selection.
    func replyText(answer: String) -> String? {
        guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              answer.utf8.count <= 128 * 1024 else { return nil }
        let reply = ["answer": answer, "question": title, "questionItemId": questionItemID]
        guard let data = try? JSONSerialization.data(
            withJSONObject: [reply], options: [.sortedKeys, .withoutEscapingSlashes],
        ),
            let json = String(data: data, encoding: .utf8) else { return nil }
        let text = "<send_user_message_question_reply>\n" + json + "\n</send_user_message_question_reply>"
        return text.utf8.count <= 256 * 1024 ? text : nil
    }
}
