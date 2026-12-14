import Foundation

enum BenchmarkTUIScreenState: String, Codable, Equatable, Sendable {
    case authenticatedReady = "authenticated_ready"
    case interactiveReady = "interactive_ready"
    case loginRequired = "login_required"
    case trustRequired = "trust_required"
    case unclassified
}

struct BenchmarkTUISignalEvidence: Codable, Equatable, Sendable {
    let hasBanner: Bool
    let hasInputPrompt: Bool
    let hasModelHint: Bool
    let hasSetupHint: Bool
    let isEmpty: Bool
}

enum BenchmarkTUIScreenClassifier {
    static let maximumInspectedBytes = 65536

    static func classify(_ text: String) -> BenchmarkTUIScreenState {
        let bounded = boundedText(text).lowercased()
        if containsAny(loginHints, in: bounded) {
            return .loginRequired
        }
        if containsAny(trustHints, in: bounded) {
            return .trustRequired
        }
        if let fullScreen = BenchmarkFullScreenTUI(bounded) {
            return fullScreen.isIdleWithModel ? .authenticatedReady : .unclassified
        }
        if bounded.contains("openai codex"), containsAny(modelHints, in: bounded) {
            return .authenticatedReady
        }
        if hasCodexInputPrompt(in: bounded) {
            return .interactiveReady
        }
        return .unclassified
    }

    static func signals(_ text: String) -> BenchmarkTUISignalEvidence {
        let bounded = boundedText(text).lowercased()
        let fullScreen = BenchmarkFullScreenTUI(bounded)
        return BenchmarkTUISignalEvidence(
            hasBanner: bounded.contains("openai codex"),
            hasInputPrompt: fullScreen?.hasEmptyComposer ?? hasCodexInputPrompt(in: bounded),
            hasModelHint: fullScreen?.hasModelLine ?? containsAny(modelHints, in: bounded),
            hasSetupHint: containsAny(loginHints, in: bounded),
            isEmpty: bounded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        )
    }
}

/// The full-screen start view of Codex CLI 0.177.4. It has no boxed `model:` row as in 0.150.1:
///
///     >_ OpenAI Codex (v0.177.4)
///        /work/folder
///     › Ask Codex to do anything
///       <model> <effort> · /work/folder
///       ← for agents · ? for shortcuts
///
/// The header and the composer appear before the model is known, and dialogs keep the header. So the
/// whole idle layout has to match in this order. For about 15 s after the start, 0.177.4 also draws
/// moving braille dots around the composer; `waitForReady` still waits for two quiet seconds, so the
/// reported ready time includes this animation although model and composer are already on screen.
///
/// The wording above is the contract. A later CLI with other wording stays unclassified until its
/// screen has been checked.
struct BenchmarkFullScreenTUI {
    let hasReleaseHeader: Bool
    let hasDirectory: Bool
    let hasEmptyComposer: Bool
    let hasModelLine: Bool
    let hasIdleFooter: Bool

    var isIdleWithModel: Bool {
        hasReleaseHeader && hasDirectory && hasEmptyComposer && hasModelLine && hasIdleFooter
    }

    /// Expects lowercased screen text; nil when the screen has no unboxed Codex header row.
    init?(_ text: String) {
        let rows = text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let header = rows.firstIndex(where: { $0.hasPrefix(">_ openai codex") }) else { return nil }
        hasReleaseHeader = rows[header].wholeMatch(of: />_ openai codex \(v\d+\.\d+\.\d+\)/) != nil
        let body = rows[(header + 1)...]
        hasDirectory = body.first?.wholeMatch(of: /[\/~].*/) != nil
        let composer = body.lastIndex(of: "› ask codex to do anything")
        let belowComposer = composer.map { body[($0 + 1)...] } ?? []
        hasEmptyComposer = composer != nil && !body.contains { $0.contains("esc to interrupt") }
        hasModelLine = belowComposer.first?.wholeMatch(of: /\S.* · [\/~].*/) != nil
        hasIdleFooter = belowComposer.dropFirst().last?.contains("? for shortcuts") ?? false
    }
}

private extension BenchmarkTUIScreenClassifier {
    static let loginHints = [
        "sign in with chatgpt", "sign in to codex", "log in to codex", "auth.openai.com/codex/device",
        "use device code",
    ]
    static let trustHints = [
        "do you trust the contents of this directory", "trust this directory", "trust this project",
    ]
    /// The boxed layout's own row. `/model` is no hint: the start tips name it before a model is known.
    static let modelHints = ["model:"]

    static func hasCodexInputPrompt(in text: String) -> Bool {
        text.split(separator: "\n", omittingEmptySubsequences: true)
            .last?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "›"
    }

    static func boundedText(_ text: String) -> String {
        let bytes = text.utf8.suffix(maximumInspectedBytes)
        for offset in 0 ... min(3, bytes.count) {
            if let bounded = String(bytes: bytes.dropFirst(offset), encoding: .utf8) {
                return bounded
            }
        }
        return ""
    }

    static func containsAny(_ values: [String], in text: String) -> Bool {
        values.contains(where: text.contains)
    }
}
