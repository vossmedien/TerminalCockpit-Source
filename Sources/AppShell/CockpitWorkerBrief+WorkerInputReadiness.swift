import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// Whether a Claude Code or Codex terminal waits for input: its prompt is on screen, no trust
/// question is open and no turn is running.
enum WorkerInputReadiness {
    static func isReady(_ screen: String) -> Bool {
        let lines = screen.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let hasPrompt = lines.contains { $0.hasPrefix("❯") || $0.hasPrefix("›") }
        let busy = screen.localizedCaseInsensitiveContains("esc to interrupt")
            || screen.localizedCaseInsensitiveContains("do you trust") || isCodexTrustPrompt(screen)
            || ClaudeTrustPrompt.isAwaiting(screen)
        return hasPrompt && !busy && !CodexScreenActivity.hasFailedEndpoint(screen)
    }

    static func isCodexTrustPrompt(_ screen: String) -> Bool {
        let compact = screen.filter { !$0.isWhitespace }
        return compact.contains("Trustthisfolder?") && compact.contains("›1.Trustandcontinue")
    }
}
