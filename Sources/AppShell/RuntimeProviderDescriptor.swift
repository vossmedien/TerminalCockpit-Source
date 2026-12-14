import CoreDomain

/// What the Cockpit knows about one provider, as data instead of `switch` branches (ADR 0025).
/// A new provider adds a row; providers without a row keep the neutral defaults of
/// `RuntimeProviderCatalog` (AGENTS.md, memory packs, no restart traits).
struct RuntimeProviderDescriptor: Equatable {
    let id: RuntimeProviderID
    let title: String
    let shortLabel: String
    let pickerLabel: String
    let canvasSymbol: String
    let instructionFile: String
    let supportsMemoryPacks: Bool
    let supportsFastMode: Bool
    let engineIdentifier: String
    let supportsNativeGoals: Bool
    let supportsCodexGoalProtocol: Bool
    let confirmsCodexTrustDialog: Bool
    let modelSelectionHint: String
    let restartTraits: RuntimeRestartTraits

    static let all: [Self] = [
        Self(
            id: .codex, title: "OpenAI · Codex", shortLabel: "Codex", pickerLabel: "OpenAI",
            canvasSymbol: "terminal", instructionFile: "AGENTS.md", supportsMemoryPacks: true,
            supportsFastMode: true, engineIdentifier: "codex", supportsNativeGoals: true,
            supportsCodexGoalProtocol: true, confirmsCodexTrustDialog: true,
            modelSelectionHint: "Die verfügbaren Modelle und Reasoning-Stufen stammen live vom Codex App-Server.",
            restartTraits: .init(backgroundEndsWithProcess: false, nativeGoalResumes: true),
        ),
        Self(
            id: .claude, title: "Claude Code", shortLabel: "Claude", pickerLabel: "Claude Code",
            canvasSymbol: "sparkle", instructionFile: "CLAUDE.md", supportsMemoryPacks: false,
            supportsFastMode: true, engineIdentifier: "claude", supportsNativeGoals: true,
            supportsCodexGoalProtocol: false, confirmsCodexTrustDialog: false,
            modelSelectionHint: "Die Modelle und Effort-Stufen gehören zur installierten Claude-Code-CLI.",
            restartTraits: .init(backgroundEndsWithProcess: true, nativeGoalResumes: false),
        ),
        Self(
            id: .deepSeek, title: "DeepSeek · Codex", shortLabel: "DeepSeek", pickerLabel: "DeepSeek",
            canvasSymbol: "water.waves", instructionFile: "AGENTS.md", supportsMemoryPacks: true,
            supportsFastMode: true, engineIdentifier: "codex", supportsNativeGoals: true,
            supportsCodexGoalProtocol: true, confirmsCodexTrustDialog: true,
            modelSelectionHint: "Die verfügbaren Modelle und Reasoning-Stufen stammen live vom DeepSeek-Server.",
            restartTraits: .init(backgroundEndsWithProcess: false, nativeGoalResumes: true),
        ),
        Self(
            id: .xAI, title: "xAI · Codex", shortLabel: "xAI", pickerLabel: "xAI",
            canvasSymbol: "terminal", instructionFile: "AGENTS.md", supportsMemoryPacks: true,
            supportsFastMode: true, engineIdentifier: "codex", supportsNativeGoals: true,
            supportsCodexGoalProtocol: true, confirmsCodexTrustDialog: true,
            modelSelectionHint: "Die verfügbaren Modelle und Reasoning-Stufen stammen live vom xAI-Endpunkt.",
            restartTraits: .init(backgroundEndsWithProcess: false, nativeGoalResumes: true),
        ),
        // A first-class provider now: chat and lead selectable like Codex, Claude and DeepSeek.
        // Plugin goals are observed read-only. They do not grant Codex native Goal resume;
        // the lead's acceptance of `cockpit_report` still decides when a worker is done.
        Self(
            id: .openCode, title: "OpenCode", shortLabel: "OpenCode", pickerLabel: "OpenCode",
            canvasSymbol: "chevron.left.forwardslash.chevron.right", instructionFile: "AGENTS.md",
            supportsMemoryPacks: false,
            supportsFastMode: false, engineIdentifier: "opencode", supportsNativeGoals: false,
            supportsCodexGoalProtocol: false, confirmsCodexTrustDialog: false,
            modelSelectionHint: "Die verfügbaren Modelle stammen live von der konfigurierten OpenCode-CLI.",
            restartTraits: .init(backgroundEndsWithProcess: false, nativeGoalResumes: false),
        ),
        Self(
            id: .antigravity, title: "Google AI · Antigravity", shortLabel: "Antigravity",
            pickerLabel: "Google AI", canvasSymbol: "arrow.up.circle", instructionFile: "GEMINI.md",
            supportsMemoryPacks: false, supportsFastMode: false, engineIdentifier: "antigravity",
            supportsNativeGoals: false, supportsCodexGoalProtocol: false, confirmsCodexTrustDialog: false,
            modelSelectionHint: "Die verfügbaren Gemini-Modelle und Reasoning-Stufen stammen aus der Antigravity-CLI.",
            restartTraits: .init(backgroundEndsWithProcess: false, nativeGoalResumes: false),
        ),
    ]

    static func of(_ provider: RuntimeProviderID) -> Self? {
        all.first { $0.id == provider }
    }

    static func resolved(_ provider: RuntimeProviderID) -> Self {
        let fallback = provider.rawValue.capitalized
        return of(provider) ?? Self(
            id: provider,
            title: fallback,
            shortLabel: fallback,
            pickerLabel: fallback,
            canvasSymbol: "terminal",
            instructionFile: "AGENTS.md",
            supportsMemoryPacks: true,
            supportsFastMode: false,
            engineIdentifier: provider.rawValue,
            supportsNativeGoals: false,
            supportsCodexGoalProtocol: false,
            confirmsCodexTrustDialog: false,
            modelSelectionHint: "",
            restartTraits: .init(backgroundEndsWithProcess: false, nativeGoalResumes: false),
        )
    }
}

/// What a restart of the Cockpit means for a provider's sessions (see `CockpitTurnContinuation`).
struct RuntimeRestartTraits: Equatable {
    /// Background work the Cockpit sees ends with the provider's process, so it counts as work.
    let backgroundEndsWithProcess: Bool
    /// An active native goal resumes the session by itself after a restart.
    let nativeGoalResumes: Bool
}

extension RuntimeProviderCatalog {
    /// A provider not listed gets neither trait: it is asked to go on whenever it was in a turn.
    static func restartTraits(of provider: RuntimeProviderID) -> RuntimeRestartTraits {
        RuntimeProviderDescriptor.of(provider)?.restartTraits
            ?? RuntimeRestartTraits(backgroundEndsWithProcess: false, nativeGoalResumes: false)
    }

    /// Codex and DeepSeek run the same CLI and share their traits, so the account suffices.
    static func restartTraits(ofAccount accountID: AccountID) -> RuntimeRestartTraits {
        restartTraits(of: provider(of: accountID, deepSeekAccountIDs: []))
    }
}
