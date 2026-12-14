import Foundation
import VoiceConversationAPI

/// A backend reply split for the voice: the full text and its status go to the model silently, and
/// only a short version of one or two sentences is spoken. The status prefix was read aloud and long
/// replies were cut at 480 bytes mid-sentence (28.09.).
enum VoiceSpokenReply {
    static let spokenCharacters = 280
    static let contextBytes = 480
    static let contextParts = 3

    /// The first one or two sentences, without Markdown, code or list marks.
    static func short(_ text: String) -> String {
        let plain = plainText(text)
        var sentences: [String] = []
        plain.enumerateSubstrings(in: plain.startIndex..., options: .bySentences) { sentence, _, _, stop in
            guard let sentence = sentence?.trimmingCharacters(in: .whitespacesAndNewlines), !sentence.isEmpty
            else { return }
            let joined = (sentences + [sentence]).joined(separator: " ")
            guard sentences.isEmpty || joined.count <= spokenCharacters else { stop = true; return }
            sentences.append(sentence)
            if sentences.count == 2 {
                stop = true
            }
        }
        let short = sentences.joined(separator: " ")
        guard short.count > spokenCharacters else { return short }
        let cut = short.prefix(spokenCharacters)
        return (cut.range(of: " ", options: .backwards).map { String(cut[..<$0.lowerBound]) } ?? String(cut)) + " …"
    }

    /// Status and full text for the model to answer follow-ups, in pieces the provider accepts.
    static func context(status: String, text: String) -> [String] {
        var rest = "Bestätigter Auftragsstatus: \(status). Volltext, nicht vorlesen: \(text)"
        var parts: [String] = []
        while !rest.isEmpty, parts.count < contextParts {
            let part = VoiceTextLimit.prefix(rest, utf8Bytes: contextBytes)
            guard !part.isEmpty else { break }
            parts.append(part)
            rest.removeFirst(part.count)
        }
        return parts
    }

    private static func plainText(_ text: String) -> String {
        let withoutCode = text.replacingOccurrences(of: "```[\\s\\S]*?```", with: " ", options: .regularExpression)
        return withoutCode.split(separator: "\n").map { line in
            line.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "^([-*•]|\\d+\\.|#+)\\s+", with: "", options: .regularExpression)
        }
        .filter { !$0.isEmpty }
        .map { $0.last.map { ".!?:".contains($0) } == true ? $0 : $0 + "." }
        .joined(separator: " ")
        .replacingOccurrences(of: "[*_`]", with: "", options: .regularExpression)
    }
}
