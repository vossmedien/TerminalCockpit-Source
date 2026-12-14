import ClaudeCLIAdapter
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

/// Marked fallback (TC#270): Claude Code's app grant for Computer Use ("Computer Use wants to control
/// these apps"). Verified on Claude Code 2.1.337 (06.12.2026) and docs (code.claude.com/docs/en/computer-use):
/// Claude asks once per app and session, also in bypass mode, and no pre-configuration or CLI setting
/// grants apps ahead. Therefore key confirmation remains a marked fallback in the ratchet allowlist.
/// Unlike a permission prompt it draws its two options without numbers, ignores digits and starts on "Deny".
/// Screen and keys observed in a real terminal on 2.1.325 (16.11.2026): ↓ moves to "Allow for this session
/// (N apps)", Return grants, Esc denies. The card numbers the rows in screen order, so "Deny" stays option 1
/// and the Cockpit's yes/no YOLO, which takes an agreeing first option, never grants an app.
enum ClaudeComputerUsePrompt {
    static let deny = 1
    static let allow = 2
    static let denyLabel = "Deny, and tell Claude what to do differently"

    struct Dialog: Equatable {
        /// The dialog's words from its title down to the options: reason, apps, hidden apps.
        let prompt: String
        let choices: [TerminalChoice]
        let apps: [String]
        let reason: String?
        let allowSelected: Bool
    }

    /// The open grant dialog at the bottom of the screen; a quoted title in prose is none: the two
    /// option rows, one with the cursor, and the "Enter to confirm" footer as the last row with text.
    static func dialog(in screen: String) -> Dialog? {
        guard screen.contains("Allow"), screen.contains("Deny") else { return nil }
        let rows = screen.split(separator: "\n", omittingEmptySubsequences: false)
        guard let lastText = rows.lastIndex(where: { !$0.allSatisfy(\.isWhitespace) }) else { return nil }
        let tail = Array(rows.prefix(lastText + 1).suffix(40))
        guard let footer = tail.last, compact(footer).hasPrefix("entertoconfirm"),
              let allowRow = tail.lastIndex(where: { allowCount(in: $0) != nil }), allowRow > 0,
              isDenyRow(tail[allowRow - 1]),
              tail[(allowRow + 1) ..< (tail.count - 1)].allSatisfy({ $0.allSatisfy(\.isWhitespace) }),
              let title = tail[..<allowRow].lastIndex(where: { compact($0) == "computerusewantstocontroltheseapps" }),
              let count = allowCount(in: tail[allowRow])
        else { return nil }
        let allowSelected = hasCursor(tail[allowRow])
        guard allowSelected != hasCursor(tail[allowRow - 1]) else { return nil }
        let body = tail[title ..< (allowRow - 1)].map(readable).filter { !$0.isEmpty }
        let apps = body.filter { appMarks.contains($0.first ?? " ") }
            .map { String($0.dropFirst()).trimmingCharacters(in: .whitespaces) }
        let reason = body.dropFirst().prefix { !appMarks.contains($0.first ?? " ") }.joined(separator: " ")
        return Dialog(
            prompt: String(body.joined(separator: "\n").prefix(400)),
            choices: [
                TerminalChoice(number: deny, label: denyLabel),
                TerminalChoice(
                    number: allow,
                    label: "Allow for this session (\(count) \(count == 1 ? "app" : "apps"))",
                ),
            ],
            apps: apps, reason: reason.isEmpty ? nil : reason, allowSelected: allowSelected,
        )
    }

    /// A question whose card offers the grant's options.
    static func isGrant(_ question: CockpitQuestion) -> Bool {
        question.choices.contains { $0.number == deny && $0.label == denyLabel }
    }

    /// The bytes for an option: Esc denies wherever the cursor is; "Allow" is Return once the cursor
    /// is on it, else ↓ first (the Return follows from `confirmAllow` once the screen shows it).
    static func keys(for choice: TerminalChoice, on dialog: Dialog) -> Data {
        guard choice.number == allow else { return Data([0x1B]) }
        return dialog.allowSelected ? Data("\r".utf8) : Data([0x1B, 0x5B, 0x42])
    }

    /// Sessions whose ↓ went out and whose Return is still pending: no other press may add a key.
    @MainActor static var confirming: Set<SessionID> = []

    /// After ↓: Return only once "Allow" has the cursor, so no Return can deny or reach the prompt.
    /// A frame drawn half after ↓ reads as no dialog; it is read again rather than given up.
    @MainActor
    static func confirmAllow(
        _ sessionID: SessionID, _ lifecycle: TerminalLifecycleController,
        isCurrent: @escaping @MainActor @Sendable () -> Bool,
    ) {
        confirming.insert(sessionID)
        Task { @MainActor in
            defer { confirming.remove(sessionID) }
            for _ in 0 ..< 10 {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard isCurrent() else { break }
                if dialog(in: lifecycle.liveScreenText)?.allowSelected == true {
                    _ = CockpitQuestionChoiceSending.send(Data("\r".utf8), isCurrent: isCurrent, submit: lifecycle.send)
                    return
                }
            }
            CockpitOrchestrationLog.logger.notice("computer use grant not confirmed: cursor not on Allow")
        }
    }

    private static let appMarks: Set<Character> = ["◉", "◯", "●", "○", "✔", "✓"]
    private static let cursorMarks: Set<Character> = ["❯", "›", ">"]

    /// Compared without whitespace: Claude's TUI can drop the spaces between words (`ClaudeTrustPrompt`).
    private static func compact(_ row: Substring) -> String {
        row.lowercased().filter { !$0.isWhitespace && $0 != "│" }
    }

    private static func readable(_ row: Substring) -> String {
        row.split(whereSeparator: { $0.isWhitespace || $0 == "│" }).joined(separator: " ")
    }

    private static func hasCursor(_ row: Substring) -> Bool {
        compact(row).first.map(cursorMarks.contains) == true
    }

    private static func withoutCursor(_ row: Substring) -> String {
        String(compact(row).drop { cursorMarks.contains($0) })
    }

    private static func isDenyRow(_ row: Substring) -> Bool {
        withoutCursor(row).hasPrefix("deny,andtellclaudewhattododifferently")
    }

    private static func allowCount(in row: Substring) -> Int? {
        let text = withoutCursor(row)
        guard text.hasPrefix("allowforthissession("), text.hasSuffix(")") else { return nil }
        let inner = text.dropFirst("allowforthissession(".count).dropLast()
        let digits = inner.prefix(while: \.isNumber)
        guard !digits.isEmpty, ["app", "apps"].contains(String(inner.dropFirst(digits.count))) else { return nil }
        return Int(digits)
    }
}

/// Claude sessions started in bypass mode ("--yolo") approve every tool themselves; the Cockpit grants
/// their Computer Use apps the same way, through the card's own press path, and notes it in the log and
/// the coordinator's chat. Any other session keeps the dialog as a question for the user.
@MainActor
enum CockpitComputerUseGrants {
    static var pressed: [SessionID: (prompt: String, at: Date)] = [:]
    /// The dialog stays on screen while ↓ and Return go out; one press per dialog.
    static let settle: TimeInterval = 10

    static func shouldPress(_ sessionID: SessionID, prompt: String, now: Date = Date()) -> Bool {
        if let last = pressed[sessionID], last.prompt == prompt, now.timeIntervalSince(last.at) < settle {
            return false
        }
        pressed[sessionID] = (prompt, now)
        return true
    }

    static func record(asker: String, dialog: ClaudeComputerUsePrompt.Dialog) -> String {
        let apps = dialog.apps.isEmpty ? "?" : dialog.apps.joined(separator: ", ")
        let reason = dialog.reason ?? "–"
        return String(
            localized: """
            **Computer Use automatisch erlaubt (YOLO)** · \(asker) im Bypass-Modus: Apps \(apps) · Grund: \(reason)
            """,
            bundle: .main,
        )
    }
}

extension CockpitRootView {
    /// Grants the Computer Use apps a bypass session asks for; the rest of the questions stay.
    func questionsAfterComputerUseGrants(_ questions: [CockpitQuestion]) -> [CockpitQuestion] {
        questions.filter { question in
            guard let dialog = bypassComputerUseDialog(question),
                  let allow = dialog.choices.first(where: { $0.number == ClaudeComputerUsePrompt.allow })
            else { return true }
            guard CockpitComputerUseGrants.shouldPress(question.sessionID, prompt: dialog.prompt) else { return false }
            // A press that did not go out leaves the dialog with the user, and the next tick may try again.
            guard pressInTerminal(question, allow) else {
                CockpitComputerUseGrants.pressed[question.sessionID] = nil
                return true
            }
            OrchestrationAutomaticInputs.shared.note(nil, in: question.sessionID)
            let record = CockpitComputerUseGrants.record(asker: question.asker, dialog: dialog)
            CockpitOrchestrationLog.logger.notice(
                "computer use granted in bypass session \(question.sessionID.rawValue.uuidString, privacy: .public)",
            )
            Task { await orchestration?.noteInChat(record, visible: true) }
            return false
        }
    }

    private func bypassComputerUseDialog(_ question: CockpitQuestion) -> ClaudeComputerUsePrompt.Dialog? {
        guard question.choices.count == 2,
              let session = workspaceSessions.first(where: { $0.id == question.sessionID }), session.isClaudeSession,
              ClaudeSessionSupport.permissionMode(for: session.permissions) == .bypassPermissions,
              let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let dialog = ClaudeComputerUsePrompt.dialog(in: runtime.lifecycle.liveScreenText),
              dialog.choices == question.choices
        else { return nil }
        return dialog
    }
}
