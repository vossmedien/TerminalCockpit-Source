import CoreDomain
import Foundation

/// `agy` (Antigravity CLI) asks once per folder "Trust this folder?" with "Yes, I trust this folder" and
/// "No, exit", marking the selection with an ASCII `>` (TC#328). Claude's dialog and its `❯` marker are
/// `ClaudeTrustPrompt`'s; this one is answered only in a worktree the Cockpit made for its own worker.
enum AntigravityTrustPrompt {
    /// Compared without whitespace: read terminal text can lose the spaces between words.
    private static func compact(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace }
    }

    /// The question and both answers: prose quoting one line is no overlay.
    /// Current `agy` prints "Do you trust the contents of this project?"; older builds printed "Trust this folder?".
    static func isAwaiting(_ text: String) -> Bool {
        let compact = compact(text)
        let asksTrust = compact.contains("trustthisfolder?") || compact.contains("trustthecontentsofthisproject?")
        return asksTrust && compact.contains("yes,itrustthisfolder")
            && compact.contains("no,exit")
    }

    /// The `>` marker, with or without the menu's number, sits on "Yes, I trust this folder".
    static func isYesSelected(_ text: String) -> Bool {
        guard let marker = try? Regex(#">(\d+\.)?yes,itrustthisfolder"#) else { return false }
        return compact(text).contains(marker)
    }

    /// Only a worker the Cockpit delegated to `agy` in its own worktree, named after that delegation
    /// (`<repo>-antigravity-<id>`, `GitWorktrees.plan`), in a project the user registered — either as a
    /// lead-linked worker (`link`) or an external/board-started worker (`externalLink`). A tile the user
    /// opened, the project folder, another checkout or any other folder is never trusted on their behalf.
    @MainActor
    static func mayConfirm(
        _ session: WorkspaceSession, link: WorkerLink?, externalLink: ExternalWorkerLink? = nil,
        registeredProjects: Set<ProjectID>,
    ) -> Bool {
        guard registeredProjects.contains(session.projectID) else { return false }
        if let link {
            guard link.provider == WorkerProvider.antigravity.rawValue, let worktree = link.worktree,
                  CockpitRemovedWorktrees.isOwnWorktree(session, link: link),
                  let id = CockpitRemovedWorktrees.delegationID(ofWorktree: worktree),
                  link.delegationID.lowercased().hasPrefix(id.lowercased()),
                  (link.projectID ?? session.projectID) == session.projectID
            else { return false }
            return true
        }
        guard let externalLink, session.isAntigravitySession, let worktree = externalLink.worktree,
              let branch = externalLink.branch,
              (externalLink.projectID ?? session.projectID) == session.projectID,
              Self.matchesExternalAntigravityWorktree(
                  sessionPath: session.path, worktree: worktree, branch: branch,
                  delegationID: externalLink.delegationID,
              )
        else { return false }
        return true
    }

    /// External and board-started `agy` workers live in `<repo>-antigravity-<slug>` on branch
    /// `cockpit/antigravity-<slug>` (`GitWorktrees.Plan`), covering both 8-hex external IDs and
    /// `board-<nr>-<hash>` / `board-intake-<hash>` delegations without matching arbitrary repo names.
    private static func matchesExternalAntigravityWorktree(
        sessionPath: String, worktree: String, branch: String, delegationID: String,
    ) -> Bool {
        guard URL(fileURLWithPath: worktree).standardizedFileURL
            == URL(fileURLWithPath: sessionPath).standardizedFileURL,
            branch.hasPrefix("cockpit/antigravity-") else { return false }
        let branchSuffix = String(branch.dropFirst("cockpit/".count))
        let folder = URL(fileURLWithPath: worktree).lastPathComponent.lowercased()
        guard folder.hasSuffix("-\(branchSuffix.lowercased())") else { return false }
        let rawSlug = String(branchSuffix.dropFirst("antigravity-".count)).lowercased()
        let baseSlug = stripCollisionSuffix(rawSlug)
        let normalizedID = delegationID.lowercased()
            .map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }
        let compactID = String(normalizedID).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return !baseSlug.isEmpty && compactID.hasPrefix(baseSlug)
    }

    private static func stripCollisionSuffix(_ slug: String) -> String {
        guard let dash = slug.lastIndex(of: "-") else { return slug }
        let tail = slug[slug.index(after: dash)...]
        guard !tail.isEmpty, tail.count < 4, tail.allSatisfy(\.isNumber) else { return slug }
        return String(slug[..<dash])
    }
}

/// The `agy` processes whose overlay was answered: one Return per process, so a screen that still shows
/// the overlay after the answer never sends a second one into the worker's input. `read` holds the output
/// last read per tile, so a tick without new output reads no screen (as `CockpitClaudeTrustScreens`).
@MainActor
enum AntigravityTrustAnswers {
    struct Read: Equatable {
        let process: Int32
        let sequence: Int
    }

    static var answered: [SessionID: Int32] = [:]
    static var read: [SessionID: Read] = [:]

    /// Only a tile that is gone ends its records: a tick that briefly misses its link or runtime keeps them.
    static func retain(_ ids: Set<SessionID>) {
        answered = answered.filter { ids.contains($0.key) }
        read = read.filter { ids.contains($0.key) }
    }
}

extension WorkspaceSessionRuntime {
    /// Confirms only while the visible screen shows the overlay with "Yes" selected: a Return on
    /// "No, exit" would end the worker.
    @discardableResult
    func confirmAntigravityTrustPrompt() -> Bool {
        guard lifecycle.isRunning, let process = lifecycle.processIdentifier,
              AntigravityTrustAnswers.answered[sessionID] != process
        else { return false }
        let read = AntigravityTrustAnswers.Read(process: process, sequence: lifecycle.outputSequence)
        guard AntigravityTrustAnswers.read[sessionID] != read else { return false }
        AntigravityTrustAnswers.read[sessionID] = read
        let screen = lifecycle.currentViewportText
        guard AntigravityTrustPrompt.isAwaiting(screen), AntigravityTrustPrompt.isYesSelected(screen),
              (try? lifecycle.send(Data("\r".utf8))) != nil
        else { return false }
        AntigravityTrustAnswers.answered[sessionID] = process
        return true
    }
}

extension CockpitRootView {
    /// `agy` keeps its trust overlay on the tile in every new worktree (TC#328). The Cockpit answers it
    /// only for its own Antigravity workers in their own worktrees (`AntigravityTrustPrompt.mayConfirm`).
    func confirmAntigravityTrustInWorktrees() {
        let links = CockpitWorkerLinks.shared.links
        let externalLinks = CockpitWorkerLinks.shared.externalLinks
        let projects = Set(projectController.projects.map(\.id))
        for session in workspaceSessions {
            guard AntigravityTrustPrompt.mayConfirm(
                session, link: links[session.id], externalLink: externalLinks[session.id],
                registeredProjects: projects,
            ), let runtime = runtimeStore.runtime(for: session.id)
            else { continue }
            runtime.confirmAntigravityTrustPrompt()
        }
        AntigravityTrustAnswers.retain(Set(workspaceSessions.map(\.id)))
    }
}
