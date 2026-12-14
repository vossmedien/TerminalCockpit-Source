import CodexAPI
import CompanionAPI
import CoreDomain
import Foundation

extension CockpitRootView {
    /// The existing account read is the only operation here. No native stop, launch, input or Goal mutation.
    func repairCatalogFromCompanion(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard command.action == .repairSession, let original = command.targetBinding,
              let request = command.repairRequest,
              command.commandID == execution.permit.authentication.requestID,
              request.capability == CockpitCompanionDiagnostics.catalogRepairCapability,
              let session = execution.target,
              let diagnostic = companionProjectDiagnostics(now: Date())[original.projectID]?.first(where: {
                  $0.id == request.diagnosticID && $0.observedAt == request.diagnosticObservedAt
                      && $0.repairCapability == request.capability && original.matches($0.target)
              }), diagnostic.target.sessionID == session.id.rawValue,
              let account = accountController.accounts.first(where: { $0.id == session.accountID })
        else { return .targetGone }
        let bound = companionCatalogReadExecution(session, original: original, execution: execution)
        do { try await bound.requireForEffect() } catch { return .notPermitted }
        let refreshed = await refreshSessionCatalog(account: .init(id: account.id, name: account.alias))
        do {
            try await bound.requireForEffect()
            guard Self.catalogRepairConfirms(refreshed, session: session) else {
                recordCompanionCatalogRepair(command, confirmed: false)
                return .alreadyProcessed
            }
        } catch {
            recordCompanionCatalogRepair(command, confirmed: false)
            return .alreadyProcessed
        }
        recordCompanionCatalogRepair(command, confirmed: true)
        return nil
    }

    private func companionCatalogReadExecution(
        _ session: WorkspaceSession, original: CompanionSessionBinding, execution: CockpitCompanionExecution,
    ) -> CockpitCompanionExecution {
        execution.targeting(
            session,
            stillCurrent: {
                !scopeStopped(session)
                    && CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil
                    && accountController.accounts
                    .contains { $0.id == session.accountID && $0.status.permitsSessionCreation }
            },
            validateNativeBinding: {
                guard await originalCompanionBinding(matching: original).map({ original.matches($0) }) == true else {
                    throw CompanionEnvelopeFailure.invalidIdentity
                }
            },
        )
    }

    static func catalogRepairConfirms(
        _ result: WorkspaceSessionAccountRefreshResult, session: WorkspaceSession,
    ) -> Bool {
        guard result.isFreshSuccess, let threadID = session.threadID,
              let reference = result.reference(for: .init(
                  accountID: session.effectiveHistoryAccountID,
                  threadID: threadID,
              ))
        else { return false }
        return reference.threadID == threadID && reference.account.id == session.effectiveHistoryAccountID
            && reference.workingDirectory == session.path && reference.reachability == .available
    }

    private func recordCompanionCatalogRepair(_ command: CompanionCommand, confirmed: Bool) {
        guard let original = command.targetBinding else { return }
        let now = Date()
        var receipt = CompanionCommandReceipt(
            commandID: command.commandID, binding: original, intentID: command.commandID.uuidString,
            phase: confirmed ? "verified" : "unknown", updatedAt: now,
        )
        let detail = confirmed
            ? "Originalthread und Verzeichnis im Katalog bestätigt; native Verbindung separat prüfen."
            : "Katalognachread nicht am Originalziel bestätigt; am Mac prüfen, keinen zweiten Auftrag senden."
        receipt.source = "SessionCatalog.refresh(account:) · gebundener Nachread"
        receipt.resultObservedAt = confirmed ? now : nil
        receipt.waitReason = confirmed ? nil : detail
        receipt.nextAction = detail
        CockpitCompanion.shared.bridge.recordReceipt(receipt, for: command)
        CockpitCompanion.shared.bridge.explainCommand(command.commandID, detail)
    }
}
