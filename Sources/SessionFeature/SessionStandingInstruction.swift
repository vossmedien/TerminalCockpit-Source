import Foundation

/// "Feste Anweisung für alle Sitzungen": one instruction of the user that every session of every
/// provider, the chats, the workers and the orchestrator follow, by default to answer in German. It is
/// read at every start of a session and every orchestrator call, so an edit applies from the next one.
/// Each provider's adapter carries it its own way; like `SessionSpeedStore` it lives beside the launch
/// arguments that use it.
public enum SessionStandingInstruction {
    public static let key = "cockpit.sessions.standing-instruction"

    /// In force until the user edits the text; an empty text means no standing instruction. What the
    /// project keeps, a pull request or a review too, follows the project's conventions.
    public static let defaultText = """
    Antworte immer auf Deutsch – in Antworten, Rückfragen, Zusammenfassungen, Berichten und Nachrichten an \
    andere Sitzungen, auch wenn eine Anweisung, eine Nachricht des Cockpits oder ein Werkzeugergebnis auf \
    Englisch ist. Code samt Kommentaren, Bezeichner, Commit-Nachrichten, Pull-Request- und Review-Texte \
    sowie Dateien folgen weiter den Konventionen des jeweiligen Projekts.
    """

    /// Every launch carries the text in one argument, which may take 64 KB and no NUL
    /// (`TerminalLaunchConfiguration`); 4000 scalars stay below 24 KB even with each one escaped for TOML.
    public static let maximumLength = 4000

    public static var current: String {
        text(stored: UserDefaults.standard.string(forKey: key))
    }

    public static func text(stored: String?) -> String {
        let text = (stored ?? defaultText).replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.unicodeScalars.count > maximumLength else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(maximumLength)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
