import ClaudeCLIAdapter
import Foundation

extension ClaudeSessionSupport {
    /// The user's standing instruction goes beside the Cockpit's own after Claude's system prompt. A
    /// resumed conversation whose recorded prompt differs from this launch's instructions renders its
    /// prompt fresh until its next compaction; it would keep the old ones otherwise, at the cost that
    /// `ClaudePromptSnapshot` describes. The relay instruction is always appended before this.
    static func addStandingInstruction(_ text: String, to request: inout ClaudeSessionLaunchRequest) async {
        if !text.isEmpty {
            request.addSystemInstruction(text)
        }
        guard case let .resume(id) = request.start, let appended = request.appendSystemPrompt else { return }
        let directory = request.workingDirectory, configuration = request.configurationDirectory
        let recorded = await Task.detached(priority: .userInitiated) {
            let transcript = ClaudeTranscriptStore.transcriptURL(
                sessionID: id, workingDirectory: directory, configurationDirectory: configuration,
            )
            return ClaudePromptSnapshot.state(of: appended, transcript: transcript)
        }.value
        request.rendersSystemPromptFresh = recorded == .stale
    }
}
