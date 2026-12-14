import ClaudeCLIAdapter
import CockpitInboxFeature
import Foundation
import ProjectFeature
import TerminalAPI
import TerminalSwiftTermAdapter

extension CockpitSessionReopenControl {
    /// A failed restore used to acquire a fresh login shell when its tile became visible.
    /// Only that untouched, non-persistent shell may be replaced by the original Codex host.
    static func replaceableRecoveryShell(_ session: WorkspaceSession, runtime: WorkspaceSessionRuntime) -> Bool {
        guard case .failed = session.restoration,
              runtime.lifecycle.isRunning, runtime.lifecycle.persistenceKey == nil,
              runtime.lifecycle.userInputGeneration == 0,
              let pid = runtime.lifecycle.processIdentifier,
              let args = RetainedTerminalProcessInspection.arguments(of: pid),
              args.count == 2, URL(fileURLWithPath: args[0]).lastPathComponent == "zsh", args[1] == "-l",
              RetainedTerminalProcessInspection.workingDirectory(of: pid)
              == SessionWorkingDirectoryPath.canonicalURL(session.path).path
        else { return false }
        return true
    }

    /// A retained CLI can outlive its account server and remain "running" forever. Only an
    /// explicit reopen may replace that exact failed frontend, and never with an editable draft.
    static func replaceableRecoveryRemote(_ session: WorkspaceSession, runtime: WorkspaceSessionRuntime) -> Bool {
        let lifecycle = runtime.lifecycle
        // The headless terminal keeps the current screen while the tile is hidden. Requiring
        // an active renderer here turned a failed retained frontend into a false no-op.
        guard !session.isClaudeSession, lifecycle.isRunning,
              lifecycle.persistenceKey != nil, let thread = session.threadID,
              let pid = lifecycle.processIdentifier,
              let arguments = RetainedTerminalProcessInspection.arguments(of: pid),
              matchesOriginalCodexProcess(
                  arguments: arguments, threadID: thread, executable: lifecycle.launchExecutable,
                  retainedProcess: lifecycle.retainedProcess, processIdentifier: pid,
              ),
              arguments.contains("--remote"),
              RetainedTerminalProcessInspection.workingDirectory(of: pid)
              == SessionWorkingDirectoryPath.canonicalURL(session.path).path else { return false }
        return failedRemoteWithEmptyDraft(full: lifecycle.liveScreenText, typed: lifecycle.liveTypedScreenText)
    }

    static func failedRemoteWithEmptyDraft(full: String, typed: String) -> Bool {
        // Codex dims the reconnect error and empty-composer hint. The typed-cell view erases
        // both, so read the failure from the full screen and the draft from non-dim cells.
        guard full.contains("Reconnect failed"), full.contains("check the endpoint, then relaunch")
        else { return false }
        let fullLines = full.components(separatedBy: "\n")
        let typedLines = typed.components(separatedBy: "\n")
        guard fullLines.count == typedLines.count else { return false }
        let trimmed = typedLines.map { $0.trimmingCharacters(in: .whitespaces) }
        guard let prompt = trimmed.lastIndex(of: "›")
        else { return false }
        let following = trimmed[(prompt + 1)...]
        guard let firstText = following.firstIndex(where: { !$0.isEmpty }) else { return false }
        // InputRows can mistake a blank line inside a wrapped draft for a footer separator.
        // Only the actual Codex status footer may follow; any other text is a draft.
        // An empty prompt can sit directly above the footer. Only the exact empty typed row
        // permits that layout; a user-typed copy of the hint is still a draft.
        // Standing leads have no Goal. The native model/CWD footer and all following
        // rows still distinguish an empty composer from a wrapped editable draft.
        guard following[firstText].hasPrefix("GPT-"), following[firstText].contains(" · /")
        else { return false }
        return following[(firstText + 1)...].allSatisfy { row in
            row.isEmpty || row.hasPrefix("? for shortcuts") || row.hasPrefix("⚠")
                || row.hasPrefix("^C quit") || row.hasPrefix("⌃c quit")
        }
    }

    static func replaceableRecoveryProcess(_ session: WorkspaceSession, runtime: WorkspaceSessionRuntime) -> Bool {
        replaceableRecoveryShell(session, runtime: runtime) || replaceableRecoveryRemote(session, runtime: runtime)
    }

    /// PID/argv provenance alone cannot prove that a remote Codex backend still responds.
    /// If the failure screen or empty-draft check is inconclusive, keep its frontend and draft.
    static func mayConfirmRunningNoOp(arguments: [String]?) -> Bool {
        guard let arguments else { return false }
        return !arguments.contains("--remote") && !arguments.contains(where: { $0.hasPrefix("--remote=") })
    }

    static func mayRestore(_ session: WorkspaceSession, runtime: WorkspaceSessionRuntime) -> Bool {
        !runtime.lifecycle.isRunning || replaceableRecoveryProcess(session, runtime: runtime)
    }

    static func originalRecoveryProcessIsCurrent(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime, pid: Int32?, birth: Date?,
    ) -> Bool {
        runtime.lifecycle.processIdentifier == pid && pid.flatMap(ProcessAncestry.startDate) == birth
            && replaceableRecoveryProcess(session, runtime: runtime)
            && runtime.accountID == session.accountID && runtime.threadID == session.threadID
            && runtime.lifecycle.processIdentifier.flatMap(SessionDirectoryRepair.processDirectory)
            .map(SessionWorkingDirectoryPath.canonicalURL)?.path
            == SessionWorkingDirectoryPath.canonicalURL(session.path).path
    }

    static func matchesOriginalCodexProcess(
        arguments: [String], threadID: String, executable: URL?,
        retainedProcess: RetainedTerminalProcess? = nil, processIdentifier: Int32? = nil,
    ) -> Bool {
        if let retainedProcess {
            // A retained configuration uses /usr/bin/true, which never launches. Verify the
            // original PID/birth/CWD/thread/account proof instead of that placeholder name.
            return retainedProcess.identity.processIdentifier == processIdentifier
                && retainedProcess.resumedThreadID == threadID
                && RetainedTerminalProcessInspection.matches(retainedProcess)
        }
        // SwiftTerm passes the validated executable path to exec(2), but deliberately records
        // its basename as argv[0] (`execName`). Keep the path in the lifecycle as the bound,
        // validated identity and compare procargs2 to that exact argv[0] representation.
        guard let executable, arguments.first == executable.lastPathComponent,
              let resume = arguments.firstIndex(of: "resume"), resume + 1 < arguments.count
        else { return false }
        return arguments[resume + 1] == threadID
    }

    /// A first start names its thread with `--session-id`, a later one with `--resume`.
    static func matchesOriginalClaudeProcess(arguments: [String], threadID: String) -> Bool {
        guard arguments.first.map({ URL(fileURLWithPath: $0).lastPathComponent }) == "claude",
              let binding = arguments.firstIndex(where: { $0 == "--resume" || $0 == "--session-id" }),
              binding + 1 < arguments.count
        else { return false }
        return arguments[binding + 1] == threadID
    }

    static func matchesOriginalClaudeRuntime(
        _ session: WorkspaceSession, arguments: [String], process: Int32, birth: Date,
        accounts: ClaudeAccountsController = .shared,
    ) -> Bool {
        guard let thread = session.threadID else { return false }
        guard accounts.isAPI(session.accountID) else {
            return matchesOriginalClaudeProcess(arguments: arguments, threadID: thread)
        }
        // API consoles retain their own fresh receipt while idle, working or awaiting a question.
        // Bind the planner's argv metadata too; a Python process alone proves no Claude runtime.
        guard accounts.account(session.accountID)?.isAPI == true,
              let directory = accounts.configurationDirectory(for: session.accountID),
              let conversation = UUID(uuidString: thread), arguments.count == 5,
              ["python3", "Python"].contains(URL(fileURLWithPath: arguments[0]).lastPathComponent),
              arguments[1] == "-u", arguments[2] == "-c", !arguments[3].isEmpty,
              let metadata = try? JSONSerialization.jsonObject(with: Data(arguments[4].utf8)) as? [String: Any],
              metadata["session"] as? String == conversation.uuidString.lowercased(),
              metadata["readiness"] as? String == ClaudeUsageBridge.apiReadinessURL(forTile: session.id.rawValue).path,
              metadata["transcript"] as? String == ClaudeTranscriptStore.transcriptURL(
                  sessionID: conversation, workingDirectory: URL(fileURLWithPath: session.path),
                  configurationDirectory: directory,
              ).path else { return false }
        return ClaudeUsageBridge.apiConsoleInput(
            tile: session.id.rawValue, conversation: conversation, process: process, startedAt: birth,
        ) != nil
    }
}

extension CockpitRootView {
    func runningSessionReopen(_ expected: WorkspaceSession) throws -> (Int32, Date) {
        guard let current = workspaceSessions.first(where: { $0.id == expected.id }),
              CockpitSessionReopenControl.sameBinding(
                  expected, current, restrictedLead: isProjectLeadTile(expected.id) && !expected.isClaudeSession,
              ),
              let runtime = runtimeStore.runtime(for: current.id), runtime.lifecycle.isRunning,
              runtime.accountID == current.accountID, runtime.threadID == current.threadID,
              let pid = runtime.lifecycle.processIdentifier, let birth = ProcessAncestry.startDate(of: pid),
              SessionDirectoryRepair.processDirectory(pid).map({ SessionWorkingDirectoryPath.canonicalURL($0).path })
              == SessionWorkingDirectoryPath.canonicalURL(current.path).path,
              let arguments = RetainedTerminalProcessInspection.arguments(of: pid),
              let thread = current.threadID,
              current.isClaudeSession
              ? CockpitSessionReopenControl.matchesOriginalClaudeRuntime(
                  current, arguments: arguments, process: pid, birth: birth,
              )
              : CockpitSessionReopenControl.matchesOriginalCodexProcess(
                  arguments: arguments, threadID: thread, executable: runtime.lifecycle.launchExecutable,
                  retainedProcess: runtime.lifecycle.retainedProcess, processIdentifier: pid,
              ) else {
            throw NativeControlError("RUNTIME_UNCONFIRMED: no exact running original binding observed.")
        }
        return (pid, birth)
    }
}
