/// The rule set of `ScreenStateCatalog.version`. Adapted from herdr's agent detection manifests
/// (Apache License 2.0); priorities keep herdr's order within each agent.
public enum ScreenStateRules {
    static let claudeSpinner = #"^\s*[*·✢✳✶✻✽]\s+\S.*…(\s+\(\d+[smh]|\s*$)"#

    public static let all: [ScreenStateRule] = claude + codex + others + generic

    static let claude: [ScreenStateRule] = [
        ScreenStateRule(
            agent: "claude", id: "blocked_form", state: .blocked, priority: 980, lines: 12,
            all: ["esc to cancel"], any: ["enter to confirm", "enter to select"],
        ),
        ScreenStateRule(
            agent: "claude", id: "live_turn", state: .working, priority: 970, lines: 12,
            anyLine: [#"^\s*[⏸⏵].*esc to interrupt"#, claudeSpinner],
        ),
        ScreenStateRule(
            agent: "claude", id: "prompt_box", state: .idle, priority: 950, lines: 6,
            anyLine: [#"^\s*❯"#], not: ["enter to select", "esc to cancel", "arrow keys to navigate"],
        ),
        ScreenStateRule(
            agent: "claude", id: "permission_prompt", state: .blocked, priority: 850, lines: 30,
            all: ["do you want to proceed?"], anyLine: [#"^\s*❯?\s*1\.\s*yes\b"#, #"^\s*❯?\s*yes\b"#],
        ),
    ]

    static let codex: [ScreenStateRule] = [
        ScreenStateRule(
            agent: "codex", id: "strong_blocker", state: .blocked, priority: 900, lines: 20,
            any: [
                "press enter to confirm or esc to cancel",
                "enter to submit answer",
                "enter to submit all",
                "allow command?",
            ],
        ),
        ScreenStateRule(
            agent: "codex", id: "weak_blocker", state: .blocked, priority: 600, lines: 20,
            any: ["[y/n]", "yes (y)"],
        ),
        ScreenStateRule(
            agent: "codex",
            id: "interrupt_hint",
            state: .working,
            priority: 500,
            lines: 12,
            all: ["esc to interrupt"],
        ),
        ScreenStateRule(
            agent: "codex",
            id: "turn_end",
            state: .idle,
            priority: 400,
            lines: 12,
            anyLine: [#"worked for \d"#],
        ),
    ]

    static let others: [ScreenStateRule] = [
        // The `question` form draws its own frame with `┃` and numbers every option inside it,
        // without the `❯`/`›` cursor Claude and Codex use. A bare Return takes the highlighted
        // option, so it is a blocked screen like any other dialog (17.11.2026, F-E). Only `┃`
        // counts: Claude, Codex and Ahoi frame their panels with `│`, and a numbered row in such
        // a frame is no OpenCode form.
        ScreenStateRule(
            agent: "opencode", id: "question_form", state: .blocked, priority: 320, lines: 30,
            anyLine: [
                #"^\s*┃\s*\d+\.\s+\S"#,
                #"^\s*┃.*type your own answer"#,
            ],
        ),
        ScreenStateRule(
            agent: "opencode", id: "permission_required", state: .blocked, priority: 300, lines: 30,
            any: ["△ permission required"],
        ),
        ScreenStateRule(
            agent: "opencode", id: "interrupt_hint", state: .working, priority: 110, lines: 30,
            // v2 shows " esc stop" in its status line; v1 wrote "esc to interrupt".
            any: ["esc stop", "esc to interrupt", "esc interrupt", "ctrl+c to interrupt"],
        ),
        ScreenStateRule(
            agent: "gemini", id: "apply_or_allow", state: .blocked, priority: 300, lines: 30,
            any: ["│ apply this change", "│ allow execution", "waiting for user confirmation"],
        ),
        ScreenStateRule(
            agent: "gemini",
            id: "esc_cancel",
            state: .working,
            priority: 100,
            lines: 30,
            all: ["esc to cancel"],
        ),
        ScreenStateRule(
            agent: "cursor", id: "approval_prompt", state: .blocked, priority: 300, lines: 30,
            any: ["run this command?", "skip (esc or n)", "(y) (enter)", "keep (n)"],
        ),
        ScreenStateRule(
            agent: "cursor",
            id: "stop_hint",
            state: .working,
            priority: 100,
            lines: 6,
            all: ["ctrl+c to stop"],
        ),
    ]

    static let generic: [ScreenStateRule] = [
        ScreenStateRule(
            agent: "generic",
            id: "yes_no",
            state: .blocked,
            priority: 50,
            lines: 6,
            any: ["[y/n]", "(y/n)"],
        ),
        ScreenStateRule(
            agent: "generic",
            id: "interrupt_hint",
            state: .working,
            priority: 40,
            lines: 8,
            any: ["esc to interrupt", "ctrl+c to interrupt"],
        ),
    ]
}

public extension ScreenStateRules {
    /// An OpenCode screen that waits for a person: its `question` form or a permission prompt.
    /// A bare Return answers the highlighted option there, so automatic input has to hold back.
    /// Only OpenCode's own rules count; the generic ones would block Claude and Codex tiles for
    /// text that merely looks like a question.
    static func openCodeWaitsForPerson(
        _ screen: String, rules: [ScreenStateRule] = all,
    ) -> Bool {
        ScreenStateCatalog.classify(
            screen, agent: "opencode", rules: rules.filter { $0.agent == "opencode" },
        ).state == .blocked
    }
}
