import CoreDomain
import TerminalAPI

extension RuntimeProviderCatalog {
    /// How the provider's CLI takes the Mac editing keys in its input box; nil leaves every key as
    /// the terminal sends it. Each set was replayed against the real CLI (Claude Code 2.1.284,
    /// Codex 0.157.1 and 0.159.0), with and without the kitty protocol, idle and during a turn;
    /// a new provider starts without one.
    static func inputEditing(for provider: RuntimeProviderID) -> TerminalInputEditProfile? {
        if provider == .claude {
            return TerminalInputEditProfile(dialect: .superKeys, commands: Set(TerminalEditCommand.allCases))
        }
        if RuntimeProviderDescriptor.of(provider)?.engineIdentifier == "codex" {
            return TerminalInputEditProfile(dialect: .readline, commands: [
                .deleteToLineStart, .deleteWordBackward, .deleteToLineEnd, .moveToLineStart, .moveToLineEnd,
                .moveWordLeft, .moveWordRight, .clearInput,
            ])
        }
        return nil
    }
}
