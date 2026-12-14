import ClaudeCLIAdapter
import Foundation
import SessionFeature

/// The input box of Claude Code or Codex: the line after the prompt marker.
enum ClaudeInputBox {
    static func contains(_ text: String, in screen: String) -> Bool {
        let probe = String(text.filter { !$0.isWhitespace }.prefix(30))
        guard !probe.isEmpty, let input = inputLines(in: screen) else { return false }
        return input.joined().filter { !$0.isWhitespace }.hasPrefix(probe)
    }

    /// Absence of a matching prefix is not a receipt: long inputs wrap or collapse into a
    /// paste marker. Require the input to be visibly empty, or the native running-turn hint.
    static func hasSubmitted(in screen: String) -> Bool {
        if screen.localizedCaseInsensitiveContains("esc to interrupt") {
            return true
        }
        guard let input = inputLines(in: screen), let first = input.first, first.isEmpty else { return false }
        return input.dropFirst().allSatisfy(\.isEmpty)
    }

    /// Whether the input line holds exactly this text and nothing else (whitespace aside). A folded
    /// paste marker proves no ownership: the user may have pasted in its place.
    static func holdsOnly(_ text: String, in screen: String) -> Bool {
        guard let draft = draft(in: screen) else { return false }
        return draft.filter { !$0.isWhitespace } == text.filter { !$0.isWhitespace }
    }

    /// TC#324: whether the pasted text has arrived completely in the input box before Return is sent.
    /// Accepts an exact unfolded match, Claude's folded paste marker with matching line-break count,
    /// or an unfolded scrolled composer whose visible box contains the text's non-whitespace tail.
    /// Rejects partial pastes and folded markers with a mismatched line count.
    static func isCompletePaste(_ text: String, in screen: String) -> Bool {
        guard let draft = draft(in: screen) else { return false }
        if holdsOnly(text, in: screen) {
            return true
        }
        if draft.hasPrefix("[Pasted text #") {
            return NativeInstructionOwnPasteProof.isClaudePasteMarker(draft, for: text)
        }
        let compactText = text.filter { !$0.isWhitespace }
        guard !compactText.isEmpty else { return true }
        // Short unfolded texts must match completely (`holdsOnly`); only long scrolled composers match by tail.
        guard compactText.count > 200 else { return false }
        let compactDraft = draft.filter { !$0.isWhitespace }
        let tail = String(compactText.suffix(24))
        return compactDraft.count >= 80 && compactDraft.hasSuffix(tail)
    }

    /// TC#324: whether the visible input box still holds only our own truncated/folded paste (safe to clear).
    static func holdsTruncatedOwnPaste(_ text: String, in screen: String) -> Bool {
        guard let draft = draft(in: screen) else { return false }
        if draft.hasPrefix("[Pasted text #") {
            return true
        }
        let compactDraft = draft.filter { !$0.isWhitespace }
        let compactText = text.filter { !$0.isWhitespace }
        guard !compactDraft.isEmpty else { return false }
        return compactText.hasPrefix(compactDraft)
    }

    /// TC#324: tracks stagnant incomplete drafts across confirm polling attempts.
    struct PasteCompletenessGate {
        private var previousDraft: String?
        private var stagnantCount = 0

        enum Verdict { case complete, wait, truncated }

        mutating func evaluate(text: String, screen: String, attempt: Int) -> Verdict {
            guard let current = ClaudeInputBox.draft(in: screen) else { return .wait }
            if ClaudeInputBox.isCompletePaste(text, in: screen) {
                return .complete
            }
            if previousDraft == current {
                stagnantCount += 1
            } else {
                previousDraft = current
                stagnantCount = 0
            }
            return attempt >= 3 && stagnantCount >= 2 ? .truncated : .wait
        }
    }

    /// What stands in Claude's input line now; nil when it is empty or not on screen.
    static func draft(in screen: String) -> String? {
        let text = (inputLines(in: screen) ?? []).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    private static func inputLines(in screen: String) -> [String]? {
        let lines = screen.components(separatedBy: .newlines).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard let marker = lines.lastIndex(where: { $0.hasPrefix("❯") || $0.hasPrefix("›") }) else { return nil }
        var input = [String(lines[marker].dropFirst()).trimmingCharacters(in: .whitespaces)]
        for line in lines.dropFirst(marker + 1) {
            if isInputEnd(line) {
                break
            }
            input.append(line)
        }
        return isPlaceholder(input) ? [""] : input
    }

    /// A new conversation shows an example prompt (`Try "fix typecheck errors"`) in its empty
    /// input. Read as a user draft, it held every handover to a fresh worker back for good.
    /// With messages queued it hints "Press up to edit queued messages …" there instead. Codex's
    /// empty composer reads "Ask Codex to do anything" (a follow-up one "Ask a follow-up question"):
    /// two AhoiBrowser workers waited on it with their brief unsent (29.09.2026).
    static func isPlaceholder(_ input: [String]) -> Bool {
        let text = input.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return (text.hasPrefix("Try \"") && text.hasSuffix("\"") && text.count > 6)
            || text.hasPrefix("Press up to edit queued messages")
            || text.hasPrefix("Press up to select a queued message")
            // Codex shows it only while the composer is empty; its status line follows below.
            || codexPlaceholders.contains(input.first?.trimmingCharacters(in: .whitespaces) ?? "")
    }

    private static let codexPlaceholders: Set = ["Ask Codex to do anything", "Ask a follow-up question"]

    /// The line below the input: Claude's frame, or the hints and status under Codex's composer.
    static func isInputEnd(_ line: String) -> Bool {
        line.hasPrefix("─") || line.contains("? for shortcuts") || line.contains("context left")
            || (line.hasPrefix("⚠") && line.contains("warning") && line.contains("f2 to view"))
    }
}

/// How an input may go into a tile: until when it waits for the tile's typing lock, and a check
/// run once the lock is held and before every Return that throws when the input must not go in
/// (a tile out of view no longer provably idle, an answer no longer wanted).
struct TypingConditions {
    /// Stable journal/question/decision identity; nil keeps legacy recovery conservative.
    var instructionID: String?
    /// Only a captured native AskUserQuestion page may bypass ordinary idle-input readiness.
    var apiQuestion: ClaudeAPIInputReceipt?
    /// Declared options of that page, checked before an irreversible answer frame is sent.
    var apiQuestionStep: QuestionDialog.Step?
    /// Copies of these conditions retain one local attempt across readiness retries.
    let attemptID = UUID()
    var identity: String {
        instructionID ?? attemptID.uuidString
    }

    var lockUntil = Date().addingTimeInterval(CockpitTypingLock.defaultWait)
    /// API admission starts after lock acquisition; a try-lock deadline must not skip Return.
    var confirmationWait: TimeInterval = 300
    /// The confirmation poll reads the app's clock and pauses between reads. A test hands both over,
    /// so a loaded host can neither cut the window short nor stretch it.
    var now: @MainActor () -> Date = { Date() }
    var sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var check: (@MainActor () async throws -> Void)?
    /// Rechecks original authority after asynchronous readiness, immediately before each
    /// synchronous paste or Return. No suspension follows a successful check before input.
    var finalCheck: (@MainActor () async throws -> Void)?
    /// Runs only after readiness guards, immediately before paste and every Return. Used for
    /// the durable sending fence; it must be idempotent within this single typing attempt.
    var beforeInput: (@MainActor () async throws -> Void)?
    var submissionConfirmed: (@MainActor () async throws -> Bool)?
    /// A worker's first brief: an input line that looks empty after Return is no receipt (the paste can
    /// still stand collapsed in the composer). Only `submissionConfirmed` ends its Return loop (TC#153).
    var requiresSubmissionProof = false
    /// Synchronous proof boundary; never called for cached text or a matching existing prefix.
    var afterSuccessfulPaste: (@MainActor (TerminalLifecycleController) throws -> Void)?
    /// Runs synchronously right before every byte this attempt writes (paste, Return, answer frame):
    /// until it ran, the caller may treat the input as provably unsent.
    var willSendBytes: (@MainActor () -> Void)?
}

extension CockpitQuestion {
    var apiQuestionPageKey: String? {
        guard route == .openOnly, let dialogOccurrenceKey, dialogOccurrenceKey.hasPrefix("api:") else { return nil }
        return dialogOccurrenceKey
    }

    @MainActor var typingInstructionID: String? {
        guard occurrenceID != nil || askedAt != nil else { return nil }
        return "question:" + CockpitQuestionPresentationSnoozes.key(self)
    }
}
