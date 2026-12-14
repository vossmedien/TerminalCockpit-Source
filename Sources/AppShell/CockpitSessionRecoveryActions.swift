import Foundation

extension CockpitRootView {
    func retryStoppedSession(for session: WorkspaceSession, skipsStartPreflight: Bool = false) {
        guard !restartIsLocked(session) else { return }
        if !skipsStartPreflight,
           requestStartPreflight(for: session, resume: .retry, startsFresh: true) {
            return
        }
        if session.isClaudeSession {
            Task { await restoreClaudeSession(adoptingFallbackWorkingDirectory(session), focusAfterRestore: true) }
            return
        }
        if requiresImportedSessionReview(session) {
            pendingImportedSessionRestore = session
            return
        }
        guard let runtime = runtimeStore.runtime(for: session.id) else {
            showSessionErrorMessage(String(
                localized: "Die lokale Terminalsession ist nicht verfügbar.",
                bundle: .main,
            ))
            return
        }
        guard !runtime.lifecycle.isRunning else { return }
        if session.threadID != nil {
            // A remote server may have ended since this frontend's last start. Resolve a
            // fresh launch for the same persisted thread rather than replaying its old URL.
            Task {
                let session = await adoptingFallbackWorkingDirectory(session)
                await restore(session.awaitingRestoration(), focusAfterRestore: true, resumes: true)
            }
            return
        }
        guard runtime.lifecycle.canRestart else {
            showSessionErrorMessage(String(
                localized: """
                Für diesen Prozess liegt kein sicherer Neustartplan vor. \
                Öffne die Session erneut über das Sessionmenü.
                """,
                bundle: .main,
            ))
            return
        }
        restartLocalProcess(runtime, session: session)
    }

    /// A stop is only lifted explicitly; a restart from "…" never does it implicitly.
    private func restartIsLocked(_ session: WorkspaceSession) -> Bool {
        if CockpitGlobalStopPolicy.shared.isStopped {
            showSessionErrorMessage(String(localized: "Zuerst Sperre aufheben.", bundle: .main))
            return true
        }
        guard CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID) else { return false }
        showSessionErrorMessage(String(localized: "Bereich gestoppt – zuerst „Fortsetzen“ wählen.", bundle: .main))
        return true
    }

    private func restartLocalProcess(_ runtime: WorkspaceSessionRuntime, session: WorkspaceSession) {
        Task {
            do {
                guard let configuration = runtime.lastResourceConfiguration else {
                    throw CockpitResourceControlError.startUnconfirmed
                }
                CockpitResourceComposition.shared.manualStarts.insert(session.id)
                defer { CockpitResourceComposition.shared.manualStarts.remove(session.id) }
                try await runtime.replaceDescriptor(session, configuration: configuration)
                projectNotice = ProjectNotice(
                    title: String(localized: "Lokaler Prozess neu gestartet", bundle: .main),
                    message: String(
                        localized: "\(session.session) verwendet denselben geprüften Startplan.",
                        bundle: .main,
                    ),
                )
            } catch {
                showSessionError(error)
            }
        }
    }

    func reconnectSessionCatalog() {
        Task {
            await refreshSessionCatalog()
            projectNotice = ProjectNotice(
                title: String(localized: "Verbindungsstatus aktualisiert", bundle: .main),
                message: sessionCatalogController.failures.isEmpty
                    ? String(localized: "Der Sessionkatalog wurde erneut geladen.", bundle: .main)
                    : String(
                        localized: "Mindestens ein Account bleibt nicht erreichbar. Details stehen im Sessionmenü.",
                        bundle: .main,
                    ),
            )
        }
    }
}
