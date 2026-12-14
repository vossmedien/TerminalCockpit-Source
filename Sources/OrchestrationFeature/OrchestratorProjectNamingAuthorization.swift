import Foundation

/// A direct project-creation request may explicitly leave its new name to the coordinator.
/// This never authorizes registering an existing folder or changes to path validation.
public enum OrchestratorProjectNamingAuthorization {
    public static func allowsNewName(request: String?, registeringExisting: Bool) -> Bool {
        guard !registeringExisting, let request else { return false }
        let text = request.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let clauses = text.components(separatedBy: CharacterSet(charactersIn: ".!?;\n"))
        let creation = clauses.contains { clause in
            matches(#"\b(projekt\w*|project\w*)\b"#, clause)
                && matches(#"\b(anlegen|anleg\w*|erstell\w*|grund\w*|create|creating|set\s+up)\b"#, clause)
                && !matches(#"\b(nicht|kein\w*|not|never|don't|do\s+not)\b"#, clause)
        }
        guard creation else { return false }
        return clauses.contains { clause in
            let name = #"\b(codename\w*|code\s+name|name\w*|ordner\w*|folder\w*)\b"#
            let delegation = #"\b(wahl\w*|such\w*|selbst|deiner|deinem|deine|pick|choose|your|yourself)\b"#
            return matches(name, clause) && matches(delegation, clause)
                && !matches(#"\b(nicht|kein\w*|not|never|don't|do\s+not)\b"#, clause)
        }
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
}
