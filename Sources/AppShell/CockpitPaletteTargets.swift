import CockpitInboxFeature
import Foundation

/// A real session, project or open question the command palette can jump to. Opening one only
/// navigates; the existing focus and question paths keep their own guards.
struct CockpitPaletteTarget: Identifiable, Equatable {
    enum Kind: Equatable {
        case question
        case session
        case project
        /// A history search hit in a workspace session (`targetID`), open or closed.
        case historySession
        /// A history search hit outside the workspace, in the project `targetID`.
        case historyProject
    }

    /// Stable across palette openings: `question:<session>:<n>`, `session:<id>` or `project:<id>`.
    let id: String
    let kind: Kind
    /// The session a question or session target opens; the project for a project target.
    let targetID: UUID
    let title: String
    /// Project, account, model and status, as the sidebar shows them.
    let detail: String
    /// Why the target cannot be opened from here; nil when it can.
    let disabledReason: String?
    /// A Codex history hit outside the workspace: opening shows the project's threads to reopen it.
    var opensThreadBrowser = false

    var isEnabled: Bool {
        disabledReason == nil
    }

    var systemImage: String {
        switch kind {
        case .question: "questionmark.bubble"
        case .session: "terminal"
        case .project: "folder"
        case .historySession, .historyProject: "text.magnifyingglass"
        }
    }
}

/// What the palette knows about one session, gathered by the root view.
struct CockpitPaletteSessionFacts: Equatable {
    let sessionID: UUID
    let name: String
    let project: String
    let account: String
    let model: String
    let status: String
    /// A running process: focusing it only navigates. Otherwise focusing restores and resumes.
    let isRunning: Bool
}

/// One open question, in the order the question board shows them.
struct CockpitPaletteQuestionFacts: Equatable {
    let sessionID: UUID
    let project: String
    let question: String
}

/// A project of the sidebar; opening it shows its sessions, nothing starts.
struct CockpitPaletteProjectFacts: Equatable {
    let projectID: UUID
    let name: String
    let path: String
}

enum CockpitPaletteTargets {
    /// Questions first (the next open one leads), then sessions, then projects. A secondary window may navigate to
    /// running sessions only: opening anything else
    /// would restore or resume a process there.
    static func build(
        sessions: [CockpitPaletteSessionFacts],
        questions: [CockpitPaletteQuestionFacts],
        projects: [CockpitPaletteProjectFacts],
        isPrimaryWindow: Bool,
    ) -> [CockpitPaletteTarget] {
        let byID = Dictionary(sessions.map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first })
        var counts: [UUID: Int] = [:]
        let questionTargets = questions.map { question -> CockpitPaletteTarget in
            let index = counts[question.sessionID, default: 0]
            counts[question.sessionID] = index + 1
            let session = byID[question.sessionID]
            return CockpitPaletteTarget(
                id: "question:\(question.sessionID):\(index)",
                kind: .question,
                targetID: question.sessionID,
                title: question.question,
                detail: [question.project, session?.name].compactMap(\.self).joined(separator: " · "),
                disabledReason: session.flatMap { reason(for: $0, isPrimaryWindow: isPrimaryWindow) },
            )
        }
        let sessionTargets = sessions.map { session in
            CockpitPaletteTarget(
                id: "session:\(session.sessionID)",
                kind: .session,
                targetID: session.sessionID,
                title: session.name,
                detail: [session.project, session.account, session.model, session.status]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · "),
                disabledReason: reason(for: session, isPrimaryWindow: isPrimaryWindow),
            )
        }
        let projectTargets = projects.map { project in
            CockpitPaletteTarget(
                id: "project:\(project.projectID)",
                kind: .project,
                targetID: project.projectID,
                title: project.name,
                detail: project.path,
                disabledReason: nil,
            )
        }
        return questionTargets + sessionTargets + projectTargets
    }

    static func reason(for session: CockpitPaletteSessionFacts, isPrimaryWindow: Bool) -> String? {
        guard !session.isRunning, !isPrimaryWindow else { return nil }
        return String(localized: "Fortsetzen nur im Hauptfenster", bundle: .main)
    }

    /// Same trimming and case rules as the static commands. An empty query lists only the open
    /// questions, so the palette stays a command list until the user types.
    static func matching(_ targets: [CockpitPaletteTarget], query: String) -> [CockpitPaletteTarget] {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return targets.filter { $0.kind == .question } }
        return targets.filter {
            $0.title.localizedCaseInsensitiveContains(normalized)
                || $0.detail.localizedCaseInsensitiveContains(normalized)
        }
    }
}
