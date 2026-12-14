import Foundation

/// Tells a background command that only waits (`until …; do sleep 60; done`, `sleep 600`,
/// `tail -f log | grep -m1 DONE`) from one that works. A waiting loop keeps no project duty: the
/// event it waits for wakes the session anyway. Ceiling: a token allowlist over simple shell
/// syntax, not a shell parser. Anything it cannot read — command substitution, a redirect into a
/// file, a background `&`, `for`, an unknown program — counts as work, so a misread only keeps a
/// session awake. The upgrade path is a provider-side "waiting" marker for background tasks.
public enum SessionBackgroundWaitLoop {
    /// Read-only probes a waiting loop may call between its sleeps. Process probes (`pgrep`, `ps`) are
    /// left out: a loop waiting on a build nobody reports to the Cockpit would lose its follow-up.
    static let probes: Set<String> = [
        "sleep", "true", "false", ":", "test", "[", "[[", "]", "]]", "grep", "egrep", "fgrep", "cat", "ls",
        "echo", "printf", "date", "tail", "head", "wc", "stat", "jq", "break", "continue", "exit",
    ]
    static let keywords: Set<String> = ["until", "while", "do", "done", "if", "then", "else", "elif", "fi", "!"]
    static let maximumLength = 2000

    public static func isWaitOnly(_ command: String?) -> Bool {
        guard var text = command?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              text.utf8.count <= maximumLength else { return false }
        for harmless in ["2>&1", "&>/dev/null", "2>/dev/null", ">/dev/null", "> /dev/null", "2> /dev/null"] {
            text = text.replacingOccurrences(of: harmless, with: " ")
        }
        // Substitution, file redirects, here-documents and process groups can run or write anything.
        guard !["$(", "`", ">", "<", "{", "}", "(", ")"].contains(where: text.contains) else { return false }
        var waits = false
        for segment in segments(text) {
            var words = segment.split(whereSeparator: \.isWhitespace).map(String.init)
            while let first = words.first, keywords.contains(first) || isAssignment(first) {
                words.removeFirst()
            }
            guard let program = words.first else { continue }
            guard probes.contains(program) else { return false }
            if program == "sleep" || program == "tail" && words.contains(where: { ["-f", "-F"].contains($0) }) {
                waits = true
            }
        }
        return waits
    }

    /// Simple commands split at `;`, `&&`, `||`, `|` and line breaks. A lone `&` is no separator here:
    /// it starts another process, which is refused.
    static func segments(_ text: String) -> [String] {
        let joined = text.replacingOccurrences(of: "&&", with: "\n").replacingOccurrences(of: "||", with: "\n")
        guard !joined.contains("&") else { return ["&"] }
        return joined.components(separatedBy: CharacterSet(charactersIn: ";|\n"))
    }

    static func isAssignment(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        return word[..<equals].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}

public extension SessionBackgroundWork.Item {
    /// A running shell or monitor whose command only waits. Agents and unnamed work always work.
    var isWaitLoop: Bool {
        (kind == .shell || kind == .monitor) && SessionBackgroundWaitLoop.isWaitOnly(command)
    }
}
