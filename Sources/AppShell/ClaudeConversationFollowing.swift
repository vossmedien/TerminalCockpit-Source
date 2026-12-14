import ClaudeCLIAdapter
import Foundation
import ProjectFeature

extension CockpitRootView {
    /// `/resume` inside a tile switches Claude to another conversation; the tile follows it, so a
    /// restart resumes exactly what it showed (`--continue` would pick the folder's newest one).
    /// Only the tile's running process can say so: its status line file outlives the process, and
    /// following an old file mid-switch broke the transaction's binding and, after the rollback,
    /// put the target's conversation on the source's account (TC lead, 31.10.2026).
    func followClaudeConversations() async {
        var starts: [UUID: Date] = [:]
        for session in workspaceSessions {
            starts[session.id.rawValue] = claudeFollowProcessStart(session)
        }
        guard !starts.isEmpty else { return }
        let reported = starts
        let current = await Task.detached(priority: .utility) {
            ClaudeUsageBridge.currentSessionIDs(drawnAfter: reported)
        }.value
        var changed = false
        for session in workspaceSessions {
            guard let conversation = current[session.id.rawValue],
                  conversation.uuidString.lowercased() != session.threadID?.lowercased(),
                  // The binding may have changed while the files were read.
                  claudeFollowProcessStart(session) == starts[session.id.rawValue],
                  ClaudeTranscriptStore.transcriptExists(
                      sessionID: conversation, workingDirectory: URL(fileURLWithPath: session.path),
                      configurationDirectory: ClaudeAccountsController.shared
                          .configurationDirectory(for: session.accountID),
                  )
            else { continue }
            replaceWorkspaceSession(session.showingClaudeConversation(conversation.uuidString.lowercased()))
            changed = true
        }
        if changed {
            _ = await persistSessionsAndTiles()
        }
    }

    /// The start of the process whose status line may rebind this tile; nil when none may.
    private func claudeFollowProcessStart(_ session: WorkspaceSession) -> Date? {
        guard session.isClaudeSession, let runtime = runtimeStore.runtime(for: session.id),
              Self.mayFollowClaudeConversation(
                  running: runtime.lifecycle.isRunning, processAccountMatches: runtime.accountID == session.accountID,
                  changingThread: CockpitNativeThreadMutation.isInProgress(session.id),
                  switchHeld: CockpitRuntimeSwitchTransactions.held.contains(session.id),
              ) else { return nil }
        return runtime.lifecycle.processIdentifier.flatMap(ProcessAncestry.startDate(of:))
    }

    static func mayFollowClaudeConversation(
        running: Bool, processAccountMatches: Bool, changingThread: Bool, switchHeld: Bool,
    ) -> Bool {
        running && processAccountMatches && !changingThread && !switchHeld
    }
}
