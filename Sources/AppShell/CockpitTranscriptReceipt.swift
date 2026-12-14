import ClaudeCLIAdapter
import CoreDomain
import Foundation

extension CockpitRootView {
    /// Evidence that Claude took an input, read from its transcript: a `/goal` shows as its active
    /// goal, anything else as a user message starting like it, written after the typing began.
    /// nil for tiles without a Claude conversation.
    func transcriptReceipt(for text: String, in session: WorkspaceSession) -> (@MainActor () async throws -> Bool)? {
        guard session.isClaudeSession, let conversation = session.threadID.flatMap(UUID.init(uuidString:)) else {
            return nil
        }
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        let since = Date().addingTimeInterval(-2)
        return {
            let transcript = await Task.detached(priority: .utility) {
                ClaudeTranscript.read(
                    sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                    tailBytes: 300_000,
                )
            }.value
            guard let transcript else { return false }
            return Self.transcriptConfirms(text, in: transcript, since: since)
        }
    }

    /// `/goal clear` is confirmed by the ended goal: read as setting a goal named "clear", it never
    /// was, and every self-requested end failed after five minutes of Returns (C8769B48, 25.10.2026).
    static func transcriptConfirms(_ text: String, in transcript: ClaudeTranscript, since: Date) -> Bool {
        if text == "/goal clear" {
            return transcript.hasGoalNotice && !transcript.hasActiveGoal && !transcript.isGoalPaused
        }
        if text.hasPrefix("/goal ") {
            let goal = String(text.dropFirst(6))
            return transcript.hasActiveGoal
                && transcript.goalCondition.map { CockpitSessionInputs.sameGoal($0, goal) } == true
        }
        return transcript.messages.contains { message in
            message.role == .user && (message.date ?? .distantPast) >= since
                && CockpitSessionInputs.sameGoal(message.text, text)
        }
    }
}
