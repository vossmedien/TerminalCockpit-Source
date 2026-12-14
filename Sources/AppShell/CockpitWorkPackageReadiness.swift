import CockpitInboxFeature
import CoreDomain
import Foundation

extension CockpitRootView {
    func workPackageDispatchReadiness(
        _ session: WorkspaceSession, package: OrchestrationWorkPackage, awaitingSubmission: Bool = false,
    ) async -> NativeInstructionReadiness {
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating else {
            return .wait("Das Hauptfenster wird noch wiederhergestellt.")
        }
        guard orchestration?.state.settings.enabled == true,
              orchestration?.isPaused == false, !CockpitRunningSessionMemory.isOrchestrationPausedByUser else {
            return .wait("Der Orchestrator ist pausiert oder ausgeschaltet.")
        }
        guard package.activeExecutionThreadID == nil else {
            return .reject("Dieses Arbeitspaket ist bereits einem nativen Kind-Thread zugeordnet.")
        }
        guard package.dependencies.allSatisfy({ id in
            orchestration?.state.workPackages.contains(where: { $0.id == id && $0.status == .verified }) == true
        }) else { return .wait("Die abhängigen Arbeitspakete sind noch nicht fachlich verifiziert.") }
        guard projectController.listedProjects.contains(where: {
            $0.id == session.projectID && projectController.isReachable($0)
        }), let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning else {
            return .wait("Projekt oder native Session ist noch nicht verbunden.")
        }
        guard CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil else {
            return .wait("Die Accountreserve erlaubt aktuell keine neue Projektarbeit.")
        }
        if let reason = await workPackageSessionWait(session) {
            return .wait(reason)
        }
        guard workspaceSessions.first(where: { $0.id == session.id }).map({
            Self.workPackageSessionMatches($0, session)
        }) == true,
            orchestration?.state.workPackages.first(where: { $0.id == package.id }) == package else {
            return .reject("Die Session oder der Auftrag hat sich während der Prüfung geändert.")
        }
        if !awaitingSubmission {
            guard await takesQueuedInput(session, lifecycle: lifecycle),
                  ClaudeInputBox.draft(in: lifecycle.liveInputScreenText) == nil else {
                return .wait("Die Session arbeitet oder enthält einen Nutzerentwurf.")
            }
        }
        return .ready
    }

    private static func workPackageSessionMatches(_ current: WorkspaceSession, _ expected: WorkspaceSession) -> Bool {
        current.id == expected.id && current.accountID == expected.accountID && current.projectID == expected.projectID
            && current.threadID == expected.threadID && current.path == expected.path
            && current.permissions == expected.permissions && current.model == expected.model
            && current.reasoning == expected.reasoning && current.isClaudeSession == expected.isClaudeSession
    }

    private func workPackageSessionWait(_ session: WorkspaceSession) async -> String? {
        if questionCenter.waitingSessionIDs.contains(session.id) || ClaudeActivityMonitor.shared
            .asksInProse(session.id) {
            return "Die Session wartet auf eine Antwort; Ignorieren beantwortet sie nicht."
        }
        guard !session.isClaudeSession else { return nil }
        guard let commands = sessionCommands, let threadID = session.threadID else {
            return "Der native Thread ist noch nicht verfügbar."
        }
        do {
            if let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: threadID),
               [.paused, .usageLimited, .budgetLimited].contains(goal.state) {
                return "Das native Ziel ist pausiert oder hat sein Budget erreicht."
            }
            return nil
        } catch { return "Der aktuelle native Zielzustand konnte noch nicht gelesen werden." }
    }
}
