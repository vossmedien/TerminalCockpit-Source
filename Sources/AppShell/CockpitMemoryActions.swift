import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    func requestMemorySwitch(for session: WorkspaceSession) {
        let provider = RuntimeProviderCatalog.provider(of: session.accountID, deepSeekAccountIDs: [])
        guard RuntimeProviderCatalog.supportsMemoryPacks(provider) else {
            showSessionErrorMessage(String(
                localized: """
                Memory Packs gelten nur für Codex-Sessions. \
                \(RuntimeProviderCatalog.title(provider)) verwaltet seine Erinnerungen selbst.
                """,
                bundle: .main,
            ))
            return
        }
        guard let reference = modelSwitchReference(for: session) else {
            showSessionErrorMessage(String(
                localized: "Die Thread-ID dieser Session fehlt. Memory kann nicht gewechselt werden.",
                bundle: .main,
            ))
            return
        }
        pendingMemorySelection = PendingMemorySelection(session: session, reference: reference)
    }

    func applyMemorySelection(
        _ request: PendingMemorySelection,
        memory: MemoryPackConfiguration,
        turnPolicy: SessionHandoffTurnPolicy,
    ) {
        pendingMemorySelection = nil
        Task {
            do {
                guard let sessionCommands else { throw SessionCommandError.accountUnavailable }
                let launch = try await sessionCommands.switchMemory(
                    request.reference,
                    to: memory,
                    turnPolicy: turnPolicy,
                )
                try await place(launch, from: request.session, placement: .currentTile)
                projectNotice = ProjectNotice(
                    title: String(localized: "Memory aktualisiert", bundle: .main),
                    message: memory.scope == .disabled
                        ? String(localized: "Keine zusätzlichen Erinnerungsdateien freigeben.", bundle: .main)
                        : String(
                            localized: "Neue Turns verwenden nur das freigegebene \(memory.scope.title).",
                            bundle: .main,
                        ),
                )
                await refreshSessionCatalog()
            } catch {
                showSessionError(error)
            }
        }
    }
}
