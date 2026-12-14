import CoreDomain
import Foundation
import TerminalAPI

/// A session input that addresses the coordinator (@orchestrator/@o) or its project lead (@l).
/// What comes before the mention goes to the session as usual.
struct SessionOrchestratorMention: Equatable {
    enum Recipient: Equatable {
        case orchestrator
        case projectLead
    }

    private(set) var sessionPart: String
    let orchestratorPart: String
    let fullText: String
    /// Rows the input occupies on screen, to clear it.
    let lineCount: Int
    var recipient: Recipient = .orchestrator
    /// Captured at Return, before waiting for the CLI to draw the user's keys.
    var projectLeadBinding: ProjectLeadBinding?
    var sourceBinding: RuntimeSwitchSourceBinding?
    /// The user's own keystrokes since the last Return hold the mention. Only then may the request
    /// steer (switch, pause, close) like the direct chat: text on screen the user did not type (a
    /// CLI's suggestion, a session's own output) never carries the user's authority.
    var typedByUser = false
    /// How many characters the user typed from the mention on: exactly what Backspace takes out.
    /// The rest of the input (the session's part) stays where it is.
    private(set) var typedTail: Int?
    /// Words before the mention that the user did not type (pasted, recalled): left in the input.
    private(set) var keepsUntypedText = false
    /// The native input edit already cleared an owned pasted draft before delegation.
    private(set) var inputAlreadyCleared = false

    mutating func markInputCleared() {
        inputAlreadyCleared = true
    }

    /// A CLI may collapse a large paste into a placeholder. Only a clipboard action into a
    /// verified empty draft supplies the complete source in that case; displayed text does not.
    static func resolveCapturedPaste(
        screen: String, typed: String, provenance: TerminalUserInputProvenance?,
    ) -> Self? {
        guard let provenance, provenance.containsManualPaste, provenance.ownsWholeDraft,
              input(in: screen) != nil, var mention = split(typed) else { return nil }
        mention.typedByUser = true
        mention.typedTail = typedTail(typed)
        return mention
    }

    /// What a Return in a session's terminal addresses to the coordinator, judged from the input
    /// line on screen and the keys the user typed.
    static func resolve(screen: String, typed: String) -> Self? {
        let typedMention = split(typed)
        guard var mention = parse(screen: screen) ?? typedMention else { return nil }
        // The mention that runs must be the one typed: another "@o" typed somewhere else in the
        // input lends no authority to machine text holding the first one.
        mention.typedByUser = typedMention
            .map { $0.recipient == mention.recipient
                && comparable($0.orchestratorPart) == comparable(mention.orchestratorPart)
            }
            ?? false
        // Only words the user typed go to the session: text before "@o" on screen may be a
        // suggestion or a leftover the user never meant to send.
        if !mention.sessionPart.isEmpty, !comparable(typed).contains(comparable(mention.sessionPart)) {
            mention.sessionPart = ""
            mention.keepsUntypedText = true
        }
        mention.typedTail = typedTail(typed)
        return mention
    }

    /// Wrapped input lines join with spaces the user never typed; compare without any.
    private static func comparable(_ text: String) -> String {
        String(text.lowercased().filter { !$0.isWhitespace })
    }

    /// Prompt markers of the input line: Claude Code "❯", Codex "›".
    static let promptMarkers: [Character] = ["❯", "›"]

    /// The text in the input box: the last prompt line and its indented continuation lines.
    static func input(in screen: String) -> (text: String, lineCount: Int)? {
        let lines = screen.components(separatedBy: .newlines)
        guard let start = lines.lastIndex(where: { line in
            line.drop { $0 == " " }.first.map(promptMarkers.contains) == true
        }) else { return nil }
        let first = lines[start].drop { $0 == " " }.dropFirst().trimmingCharacters(in: .whitespaces)
        var parts = [first]
        for line in lines[(start + 1)...] {
            guard line.hasPrefix("  "), !line.trimmingCharacters(in: .whitespaces).isEmpty,
                  !line.contains("──")
            else { break }
            parts.append(line.trimmingCharacters(in: .whitespaces))
        }
        let text = parts.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (text, parts.count)
    }

    static func parse(screen: String) -> Self? {
        guard let input = input(in: screen) else { return nil }
        return split(input.text, lineCount: input.lineCount)
    }

    /// The typed characters from the mention (with the space before it) to the end; everything
    /// typed when the mention ends the input and so addresses all of it.
    static func typedTail(_ typed: String) -> Int? {
        guard let mention = typed.range(of: mentionPattern, options: [.regularExpression, .caseInsensitive])
        else { return nil }
        let after = typed[mention.upperBound...]
            .trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
        return after.isEmpty ? typed.count : typed.distance(from: mention.lowerBound, to: typed.endIndex)
    }

    private static let mentionPattern = #"(^|\s)@(orchestrator|o|l)\b[:,]?"#

    static func split(_ text: String, lineCount: Int = 1) -> Self? {
        guard let mention = text.range(of: mentionPattern, options: [.regularExpression, .caseInsensitive])
        else { return nil }
        let before = text[..<mention.lowerBound].trimmingCharacters(in: .whitespaces)
        let after = text[mention.upperBound...]
            .trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
        // "bitte schließen @o": a mention at the end addresses the whole input to the coordinator.
        let endsWithMention = after.isEmpty
        let request = endsWithMention ? before : text[mention.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !request.isEmpty else { return nil }
        let token = text[mention].trimmingCharacters(in: .whitespaces).lowercased()
        return .init(
            sessionPart: endsWithMention ? "" : before,
            orchestratorPart: request, fullText: text, lineCount: lineCount,
            recipient: token.hasPrefix("@l") ? .projectLead : .orchestrator,
        )
    }
}
