import CoreDomain
import Foundation

extension CockpitRootView {
    /// The real sessions, projects and open questions the command palette can jump to.
    var paletteTargets: [CockpitPaletteTarget] {
        let statuses = sessionPresentationFacts().statuses
        return CockpitPaletteTargets.build(
            sessions: workspaceSessions.map { paletteFacts($0, status: statuses[$0.id] ?? .checking) },
            questions: questionCenter.questions.map {
                CockpitPaletteQuestionFacts(
                    sessionID: $0.sessionID.rawValue,
                    project: $0.project,
                    question: $0.question,
                )
            },
            projects: projectController.projects.map {
                CockpitPaletteProjectFacts(projectID: $0.id.rawValue, name: $0.name, path: $0.canonicalPath)
            },
            isPrimaryWindow: isPrimaryWindow,
        )
    }

    private func paletteFacts(_ session: WorkspaceSession, status: SessionStatus) -> CockpitPaletteSessionFacts {
        CockpitPaletteSessionFacts(
            sessionID: session.id.rawValue,
            name: session.session,
            project: session.project,
            account: session.account,
            model: session.model,
            status: status.title,
            isRunning: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
        )
    }

    /// Opens a palette target through the existing navigation. The target is looked up again,
    /// because the palette dispatches after it closed and the window or session may have changed.
    func openPaletteTarget(_ target: CockpitPaletteTarget) {
        if target.kind == .historySession || target.kind == .historyProject {
            return openPaletteHistoryTarget(target)
        }
        guard let current = paletteTargets.first(where: { $0.id == target.id }), current.isEnabled else { return }
        switch current.kind {
        case .project:
            destination = .project(ProjectID(rawValue: current.targetID))
        case .question:
            guard let question = questionCenter.questions.first(where: { $0.sessionID.rawValue == current.targetID })
            else { return }
            openQuestion(question)
        case .session:
            guard let session = workspaceSessions.first(where: { $0.id.rawValue == current.targetID }) else { return }
            selectedSessionID = session.id.rawValue
            focus(session)
        case .historySession, .historyProject:
            return
        }
    }
}
