import Foundation
import os

/// What YOLO never confirms by itself (the user's decision of 28.09.2026): production, deploy and
/// release, shared infrastructure (Caddy, VPS, server configuration, DNS) and pushing or merging to
/// main/master, like money and credentials. Since 29.09. also publishing on a platform and its
/// accounts (`PublishingOutside`). A yes there went out as "laut YOLO-Modus" once: a push to main and
/// a Caddy exception on the shared VPS. Matching words on purpose errs towards asking.
public enum OrchestrationProtectedGround {
    private static let words = #"""
    (?ix)\b(
      deploy\w* | release\w* | releasen | production | produktion\w* | produktiv\w* | prod |
      live[\s-]?schalt\w* | go[\s-]live | ausroll\w* | veröffentlich\w* |
      caddy\w* | vps | dns | nginx | infrastruktur\w* | infrastructure |
      server[\s-]?konfig\w* | server[\s-]?config\w* | server[\s-]configuration
    )\b
    """#
    /// "main" alone names files, threads and views; only a git verb beside it makes it the branch.
    private static let branch = #"(?i)\b(main|master)\b"#
    private static let gitVerb = #"(?i)\b(push\w*|merge\w*|force|rebase\w*|reset\w*|origin)\b"#

    /// The same questions and dialogs are judged every few seconds (question loop, YOLO, iPhone
    /// mirror); their regex scans took up to 10 % of the main thread with 50 tiles. The verdict
    /// depends on the text alone. Ceiling: the memo is cleared once it holds `memoLimit` texts.
    static let memoLimit = 512
    private static let memo = OSAllocatedUnfairLock(initialState: [String: Bool]())

    public static func concerns(_ text: String) -> Bool {
        if let known = memo.withLock({ $0[text] }) {
            return known
        }
        let verdict = evaluate(text)
        memo.withLock { verdicts in
            if verdicts.count >= memoLimit {
                verdicts.removeAll(keepingCapacity: true)
            }
            verdicts[text] = verdict
        }
        return verdict
    }

    static var memoCount: Int {
        memo.withLock(\.count)
    }

    private static func evaluate(_ text: String) -> Bool {
        if text.range(of: words, options: .regularExpression) != nil || IrreversibleGitWork.concerns(text)
            || PublishingOutside.concerns(text) {
            return true
        }
        return sentences(text).contains { sentence in
            sentence.range(of: branch, options: .regularExpression) != nil
                && sentence.range(of: gitVerb, options: .regularExpression) != nil
        }
    }

    /// A project-independent chat (ADR 0026) takes a step outside only after the user approved it;
    /// with `publishingStrictly` any wording of publishing, sending, signing up or accounts is the user's.
    public static func concerns(_ text: String, publishingStrictly: Bool) -> Bool {
        concerns(text) || publishingStrictly && PublishingOutside.concernsGeneralJob(text)
    }

    /// Sentences end at ".", "!" or "?" before a space, or at a line break; "main.swift" stays whole.
    private static func sentences(_ text: String) -> [String] {
        text.replacingOccurrences(of: #"[.!?](\s|$)|\n"#, with: "\u{0}", options: .regularExpression)
            .split(separator: "\u{0}").map(String.init)
    }
}

/// Git work that cannot be taken back, or that reaches beyond one repository. A delegation that
/// names such work stays with the user even in YOLO mode.
enum IrreversibleGitWork {
    private static let patterns = [
        #"(?i)filter[\s-]?(repo|branch)|\bbfg\b"#,
        #"(?i)(historie|history|commit[\s-]?verlauf)\w*\s+(\w+\s+){0,2}"#
            + #"(umschreib|neu\s+schreib|rewrite|bereinig|purge)"#,
        #"(?i)(umschreib|rewrite|purge)\w*\s+(\w+\s+){0,3}(historie|history)"#,
        #"(?i)force[\s-]?push|push\s+(-f\b|--force)|--force-with-lease"#,
        #"(?i)(branch|zweig|repo|repository|repositories)\w*\s+(\w+\s+){0,2}(lösch|delete|entfern|remove)"#,
        #"(?i)(lösch|delete|entfern|remove)\w*\s+(\w+\s+){0,2}(branch|zweig|repo|repository)"#,
        #"(?i)\b([2-9]|\d{2,})\s+(repos|repositories|repositorys|projekte)\b"#,
        #"(?i)\b(alle|sämtliche|mehrere|all|several|every)\w*\s+(\w+\s+)?(repos|repositories|repositorys)\b"#,
    ]

    static func concerns(_ text: String) -> Bool {
        patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }
}
