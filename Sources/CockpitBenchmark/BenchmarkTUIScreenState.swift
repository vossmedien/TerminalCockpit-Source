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
        return BenchmarkTUISignalEvidence(
            hasBanner: bounded.contains("openai codex"),
            hasInputPrompt: hasCodexInputPrompt(in: bounded),
            hasModelHint: containsAny(modelHints, in: bounded),
            hasSetupHint: containsAny(loginHints, in: bounded),
            isEmpty: bounded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        )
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
    static let modelHints = ["model:", "/model"]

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
