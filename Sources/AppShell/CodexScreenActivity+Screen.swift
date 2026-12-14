import CoreDomain
import Foundation
import SessionFeature

/// One screen read and what the loop derives from it (TC#80: classified off the main thread).
extension CodexScreenActivity {
    /// What a screen shows (an input question, a permission prompt, a selection) waits for the user only
    /// while the CLI itself reports a block through a hook or `OSC 7501` (TC#142, ADR 0067). Without
    /// that report the words are prose: "Wartet auf dich" counts structured signals only.
    /// OpenCode reports no status at all (no API, no OSC); its own permission and question dialogs,
    /// matched by OpenCode's own rules by id (an override may fix their wording), are its block report.
    nonisolated static func screenWaits(signal: AgentSignal?, openCodeDialog: ScreenStateMatch? = nil) -> Bool {
        signal?.isBlocked == true || openCodeDialog.map(isOpenCodeDialog) == true
    }

    /// The Antigravity CLI (`agy`) sends no status signal; while a turn runs its footer reads
    /// "esc to cancel · auto · <model>", at rest "? for shortcuts · …" (TC#323). Codex's
    /// "esc to interrupt" never appears there, so an AGY tile stayed "Bereit" while it worked.
    nonisolated static func antigravityWorks(_ screen: String) -> Bool {
        screen.split(whereSeparator: \.isNewline).suffix(4).contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("esc to cancel")
        }
    }

    nonisolated static func isOpenCodeDialog(_ match: ScreenStateMatch) -> Bool {
        match.state == .blocked && ["opencode.permission_required", "opencode.question_form"].contains(match.rule)
    }

    /// Everything the loop derives from one screen text; pure, so the periodic pass computes it off
    /// the main thread (TC#80). Only reading the text needs the terminal and thus the main actor.
    struct Classification: Sendable {
        let selectionPrompt: String?
        let showsDialogFrame: Bool
        let inputQuestion: String?
        let failedEndpoint: Bool
        let usageLimited: Bool
        let working: Bool
        let endLine: Substring?
        /// Claude's screen classified by the state rules; `nil` for other CLIs.
        let claudeState: ScreenAgentState?
        /// The merged rule catalog's match for Codex and OpenCode; `nil` for Claude.
        let fallbackMatch: ScreenStateMatch?

        nonisolated init(
            text: String, isClaude: Bool, isOpenCode: Bool, isAntigravity: Bool = false, rules: [ScreenStateRule],
        ) {
            // OpenCode v2 has no native thread status; its TUI is the only live signal. The catalog
            // knows its permission prompt and v2's "esc stop" (v1 wrote "esc to interrupt").
            let openCode = isOpenCode ? ScreenStateCatalog.classify(text, agent: "opencode", rules: rules) : nil
            let openCodeBlocked = openCode?.state == .blocked
            selectionPrompt = ClaudeTrustPrompt.isAwaiting(text) ? nil
                : TerminalChoiceParser.selectionPrompt(in: text)
            showsDialogFrame = isClaude && TerminalChoicePage.showsDialogFrame(in: text)
            let inputQuestion = isClaude ? nil
                : openCodeBlocked
                ? String(localized: "Wartet auf eine Freigabe im Terminal.", bundle: .main)
                : TerminalChoiceParser.codexInputQuestion(in: text)
            self.inputQuestion = inputQuestion
            failedEndpoint = !isClaude && !isOpenCode && CodexScreenActivity.hasFailedEndpoint(text)
            usageLimited = !isClaude && !isOpenCode && CodexUsageLimitNotice.isCurrent(in: text)
            working = isOpenCode
                ? openCode?.state == .working
                : isAntigravity
                ? CodexScreenActivity.antigravityWorks(text) && inputQuestion == nil
                : !isClaude && text.localizedCaseInsensitiveContains("esc to interrupt") && inputQuestion == nil
            endLine = isClaude || isOpenCode ? nil : CodexScreenActivity.lastEndLine(text)
            claudeState = isClaude ? ScreenStateCatalog.classify(text, agent: "claude", rules: rules).state : nil
            fallbackMatch = isClaude ? nil
                : openCode ?? ScreenStateCatalog.classify(text, agent: "codex", rules: rules)
        }
    }

    @MainActor final class Screen {
        let lifecycle: TerminalLifecycleController
        let sequence: Int
        let columns: Int?
        let rows: Int?
        let isClaude: Bool
        let isOpenCode: Bool
        let isAntigravity: Bool
        let text: String
        /// When the text was taken; a status the CLI reported later is newer than this screen.
        let readAt: Date
        let classification: Classification
        var selectionPrompt: String? {
            classification.selectionPrompt
        }

        var showsDialogFrame: Bool {
            classification.showsDialogFrame
        }

        var inputQuestion: String? {
            classification.inputQuestion
        }

        var failedEndpoint: Bool {
            classification.failedEndpoint
        }

        var usageLimited: Bool {
            classification.usageLimited
        }

        var working: Bool {
            classification.working
        }

        var endLine: Substring? {
            classification.endLine
        }

        var claudeState: ScreenAgentState? {
            classification.claudeState
        }

        /// An on-demand read: text and classification now, on the caller's (main) thread.
        convenience init(
            lifecycle: TerminalLifecycleController, isClaude: Bool, isOpenCode: Bool = false,
            isAntigravity: Bool = false, rules: [ScreenStateRule] = ScreenStateRules.all,
        ) {
            let read = Read(lifecycle: lifecycle)
            self.init(
                read: read, isClaude: isClaude, isOpenCode: isOpenCode, isAntigravity: isAntigravity,
                classification: Classification(
                    text: read.text,
                    isClaude: isClaude,
                    isOpenCode: isOpenCode,
                    isAntigravity: isAntigravity,
                    rules: rules,
                ),
            )
        }

        init(
            read: Read, isClaude: Bool, isOpenCode: Bool, isAntigravity: Bool = false,
            classification: Classification,
        ) {
            lifecycle = read.lifecycle
            sequence = read.sequence
            columns = read.columns
            rows = read.rows
            text = read.text
            readAt = read.readAt
            self.isClaude = isClaude
            self.isOpenCode = isOpenCode
            self.isAntigravity = isAntigravity
            self.classification = classification
        }

        /// What one read took from the terminal, with the output position it belongs to.
        @MainActor struct Read {
            let lifecycle: TerminalLifecycleController
            let sequence: Int
            let columns: Int?
            let rows: Int?
            let text: String
            let readAt: Date

            init(lifecycle: TerminalLifecycleController, at date: Date = Date()) {
                self.lifecycle = lifecycle
                readAt = date
                sequence = lifecycle.outputSequence
                columns = lifecycle.columns
                rows = lifecycle.rows
                text = lifecycle.liveScreenText
            }
        }

        func matches(
            _ lifecycle: TerminalLifecycleController, isClaude: Bool, isOpenCode: Bool,
            isAntigravity: Bool = false,
        ) -> Bool {
            self.lifecycle === lifecycle && sequence == lifecycle.outputSequence
                && columns == lifecycle.columns && rows == lifecycle.rows
                && self.isClaude == isClaude && self.isOpenCode == isOpenCode
                && self.isAntigravity == isAntigravity
        }
    }
}
