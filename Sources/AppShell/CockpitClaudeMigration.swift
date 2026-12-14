import CodexAPI
import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature
import SessionFeature

@MainActor
enum CockpitClaudeMigration {
    static var inFlight = Set<SessionID>()
    /// Batches running now; manual batches may run side by side on different tiles
    /// (`CockpitRuntimeSwitchQueue`). Automatic work stays out while any runs.
    private(set) static var activeBatches = 0

    /// Read by automatic paths. The setter exists for test fixtures; production uses begin/end.
    static var isRunning: Bool {
        get { activeBatches > 0 }
        set { activeBatches = newValue ? max(activeBatches, 1) : 0 }
    }

    static func begin() {
        activeBatches += 1
    }

    static func end() {
        activeBatches = max(0, activeBatches - 1)
    }
}

extension CockpitRootView {
    func validateClaudeMigrationTarget(_ accountID: AccountID, selection: SessionModelSelection) async throws {
        guard accountController.accounts.contains(where: {
            $0.id == accountID && $0.status.permitsSessionCreation
        }) else { throw ClaudeMigrationError("Der gewählte Account ist nicht verfügbar.") }
        await modelCatalogController.load(accountID: accountID, forceRefresh: true)
        guard case let .available(catalog) = modelCatalogController.state(for: accountID),
              let model = catalog.visibleModels.first(where: { $0.model == selection.model }),
              model.reasoningOptions.contains(where: { $0.effort == selection.reasoningEffort })
        else {
            throw ClaudeMigrationError(
                "Modell oder Denkstufe ist für diesen Account nicht bestätigt. Keine Session wurde gestoppt.",
            )
        }
        if let orchestration, await !(orchestration.quotaPermitsGoalResume(accountID: accountID)) {
            let reserve = orchestration.state.settings.accountReserves?.first { $0.accountID == accountID }
            let remaining: Double? = if case let .available(snapshot)? = orchestration.quotaStatuses[accountID] {
                snapshot.remainingPercent
            } else {
                nil
            }
            throw ClaudeMigrationError(AccountReserveChange.refusal(
                alias: accountReserveCandidates().first { $0.id == accountID }?.alias,
                reservePercent: reserve?.remainingPercent, remainingPercent: remaining,
            ))
        }
    }
}

struct ClaudeMigrationError: LocalizedError {
    let message: String
    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}
