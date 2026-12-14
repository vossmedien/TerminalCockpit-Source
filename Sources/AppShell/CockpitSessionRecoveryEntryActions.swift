import Foundation
import PersistenceAPI
import ReleaseChannelFeature
import SessionFeature

extension CockpitRootView {
    func projectStartActions(for project: PersistedProject) -> ProjectSessionActions {
        let draft = projectSessionDraft(for: project)
        return ProjectSessionActions(
            openHere: { requestOpen($0, from: draft, placement: .newTile) },
            openInNewTile: { requestOpen($0, from: draft, placement: .newTile) },
            create: { requestNewSession(in: project) },
            createInProject: { requestNewSession(in: $0) },
            authenticate: { openAuthenticationRecovery(for: draft) },
            systemCheck: { openSystemCheckRecovery(for: draft) },
            changeAccount: { showsAccounts = true },
            changePermissions: {},
            changeMemory: {},
            isDictating: false,
            canDictate: false,
            dictate: {},
            repairWorkingDirectory: {},
            retryLocalProcess: {},
            refreshCatalog: { Task { await refreshSessionCatalog() } },
            reconnect: reconnectSessionCatalog,
            closeTile: {},
            stop: {},
            fork: { _ in },
            handoff: { _ in },
            rename: { _ in },
            archive: { _ in },
            unarchive: { restoreArchivedSession($0) },
            unarchiveAndOpen: { request in
                restoreArchivedSession(request.reference) { confirmed in
                    request.dismissAfterConfirmation()
                    Task { @MainActor in
                        await Task.yield()
                        requestOpen(confirmed, from: draft, placement: .newTile)
                    }
                }
            },
            unarchiveState: { unarchiveState(for: $0) },
        )
    }

    func unarchiveState(for reference: ProjectSessionReference) -> ProjectSessionUnarchiveState {
        archivedSessionRecoveryController.state(for: reference)
    }

    func openAuthenticationRecovery(for session: WorkspaceSession) {
        guard requirePrimaryWindow() else { return }
        requestedAccountSystemCheckID = nil
        if let account = accountController.accounts.first(where: { $0.id == session.accountID }) {
            accountController.notice = String(
                localized: "Aktualisiere den Status von \(account.alias) und starte bei Bedarf die Anmeldung erneut.",
                bundle: .main,
            )
        } else {
            accountController.notice = String(
                localized:
                "Lege ein isoliertes Accountprofil an oder aktualisiere einen vorhandenen Accountstatus.",
                bundle: .main,
            )
        }
        showsAccounts = true
    }

    func openSystemCheckRecovery(for session: WorkspaceSession) {
        guard requirePrimaryWindow() else { return }
        guard accountController.accounts.contains(where: { $0.id == session.accountID }) else {
            accountController.notice = String(
                localized: "Das zugehörige Accountprofil ist nicht mehr verfügbar.",
                bundle: .main,
            )
            accountController.noticeFailed = true
            requestedAccountSystemCheckID = nil
            showsAccounts = true
            return
        }
        requestedAccountSystemCheckID = session.accountID
        showsAccounts = true
    }
}
