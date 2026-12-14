import Foundation
import ReleaseChannelFeature

/// Claude Code asks once per folder whether to trust it, with "No, exit" preselected.
enum ClaudeTrustPrompt {
    /// Compared without whitespace: Claude's TUI moves the cursor over blank cells, so the read
    /// terminal text can lose the spaces between words.
    /// The selection marker sits on "Yes, I trust this folder".
    static func isYesSelected(_ text: String) -> Bool {
        text.lowercased().filter { !$0.isWhitespace }.contains("❯yes,itrustthisfolder")
    }

    static func isAwaiting(_ text: String) -> Bool {
        let compact = text.lowercased().filter { !$0.isWhitespace }
        return compact.contains("yes,itrustthisfolder")
            && (compact.contains("no,exit") || compact.contains("isthisaprojectyoucreated"))
    }
}

/// Claude Code's first-run dialogs (theme/onboarding, bypass warning, login) hold every input. The
/// Cockpit prepares isolated accounts so they do not appear; one that still shows is named on the
/// tile instead of an endless "Status wird ermittelt". The Cockpit never answers them itself.
enum ClaudeSetupPrompt {
    static func isAwaiting(_ text: String) -> Bool {
        let compact = text.lowercased().filter { !$0.isWhitespace }
        // Each dialog also needs its own answer line, so prose quoting one phrase is no dialog.
        return (compact.contains("choosethetextstylethatlooksbest") && compact.contains("run/theme"))
            || (compact.contains("bypasspermissionsmode") && compact.contains("❯no,exit")
                && compact.contains("yes,iaccept"))
            || (compact.contains("selectloginmethod") && compact.contains("❯"))
    }
}

extension SessionTilePresentationStatus {
    static func claudeSetupStatus(snapshot: String) -> Self? {
        guard ClaudeSetupPrompt.isAwaiting(snapshot) else { return nil }
        return Self(
            title: String(localized: "Claude-Ersteinrichtung offen", bundle: .main),
            systemImage: "exclamationmark.triangle.fill", color: .orange, action: nil,
            detail: String(
                localized: "Claude Code wartet auf einen Einrichtungsdialog und nimmt keine Eingaben an.",
                bundle: .main,
            ),
        )
    }

    static func claudeTrustStatus(snapshot: String) -> Self? {
        guard ClaudeTrustPrompt.isAwaiting(snapshot) else { return nil }
        return Self(
            title: String(localized: "Ordner vertrauen?", bundle: .main),
            systemImage: "checkmark.shield.fill",
            color: .orange,
            action: .trustClaudeFolder,
            detail: String(
                localized: "Claude Code fragt beim ersten Start in diesem Ordner, ob du ihm vertraust.",
                bundle: .main,
            ),
        )
    }
}

extension WorkspaceSessionRuntime {
    /// Marked fallback (TC#270): every Claude launch pre-trusts its folder in the profile's `.claude.json`
    /// (`ClaudeWorkspaceTrust.trust` in `ClaudeSessionSupport.configuration`; measured on Claude Code 2.1.337:
    /// no trust dialog then). Only a tile that still shows the prompt reaches this: it moves from the
    /// preselected "No, exit" to "Yes, I trust this folder" and confirms only once the screen shows "Yes"
    /// selected, since a Return on "No" would end the session.
    @discardableResult
    func confirmClaudeTrustPrompt() -> Bool {
        attention.sample()
        // The visible screen, as the status shows it; the headless mirror does not follow Claude's TUI.
        guard lifecycle.isRunning, ClaudeTrustPrompt.isAwaiting(lifecycle.currentViewportText) else { return false }
        CockpitOrchestrationLog.logger.notice("claude trust prompt answered by the marked key fallback")
        if !ClaudeTrustPrompt.isYesSelected(lifecycle.currentViewportText) {
            guard (try? lifecycle.sendCursorDown()) != nil else { return false }
        }
        Task { @MainActor [lifecycle] in
            for _ in 0 ..< 10 {
                try? await Task.sleep(for: .milliseconds(200))
                if ClaudeTrustPrompt.isYesSelected(lifecycle.currentViewportText) {
                    try? lifecycle.send(Data("\r".utf8))
                    return
                }
            }
        }
        return true
    }
}
