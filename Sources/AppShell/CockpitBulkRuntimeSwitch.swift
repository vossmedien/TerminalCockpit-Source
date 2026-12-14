import CoreDomain
import Foundation
import SessionFeature
import SwiftUI

extension CockpitRootView {
    /// Opens the switch for several sessions, with some of them marked and a target provider preset.
    func requestBulkRuntimeSwitch(preselect: Set<SessionID>? = nil, provider: RuntimeProviderID? = nil) {
        guard requirePrimaryWindow() else { return }
        bulkRuntimeSelection = preselect
        bulkRuntimeProvider = provider
        showsBulkRuntimeSwitch = true
    }

    /// Compatibility entry point for existing callers; an empty model now means keep each model.
    func switchSessions(
        _ ids: [SessionID], to target: SessionRuntimeTarget, keepsOwnAccount: Bool,
        report: @escaping @MainActor (String) -> Void,
    ) async {
        let changes = BulkRuntimeControlRequest(
            provider: target.provider, accountID: target.accountID,
            model: target.model.isEmpty ? nil : target.model, reasoningEffort: target.reasoningEffort,
            keepsOwnAccount: keepsOwnAccount,
        )
        let receipts = await switchSessions(ids, changes: changes, userInitiated: true) { report(bulkReceiptText($0)) }
        let switched = receipts.filter { $0.outcome == .applied }.count
        report(String(localized: "\(switched) von \(receipts.count) Wechselpfaden abgeschlossen.", bundle: .main))
    }

    /// One permit governs the entire intent; a stop/release cycle cannot revive this batch. A manual
    /// batch waits for tiles another batch holds (`waiting` names them once) instead of refusing.
    @discardableResult
    func switchSessions(
        _ ids: [SessionID], changes: BulkRuntimeControlRequest,
        transition: CockpitAccountSwitchTransition? = nil,
        userInitiated: Bool = false,
        began: @escaping @MainActor (BulkRuntimeControlSubject) -> Void = { _ in },
        waiting: @escaping @MainActor (String) -> Void = { _ in },
        authorize: @escaping @MainActor @Sendable () throws -> Void = {},
        report: @escaping @MainActor (BulkRuntimeControlReceipt) -> Void,
    ) async -> [BulkRuntimeControlReceipt] {
        let subjects = BulkRuntimeControlScope.subjects(ids, includesCoordinator: changes.includesCoordinator)
        guard !subjects.isEmpty else { return [] }
        if let refusal = bulkAuthorizationRefusal(authorize) {
            return reportBlockedBulk(subjects, reason: refusal, report: report)
        }
        if CockpitGlobalStopPolicy.shared.isStopped {
            return await configureStoppedSessions(subjects, changes: changes, report: report)
        }
        // An automatic alignment must not own the batch while the host refuses starts.
        if !userInitiated, await !(CockpitResourceComposition.shared.permitsAutomaticRuntimeSwitch()) {
            return reportCancelledBulk(subjects, report: report)
        }
        // Registered before any wait, so a cancel also reaches a batch still queued behind another.
        let cancellation = BulkRuntimeCancellation.shared, batch = cancellation.begin(cancellable: userInitiated)
        defer { cancellation.end(batch) }
        // The coordinator is one more "tile": two batches never switch it at the same time.
        let tiles = Set(ids).union(changes.includesCoordinator ? [CockpitRuntimeSwitchQueue.coordinatorSlot] : [])
        if userInitiated {
            let free = await runtimeSwitchSlotsFree(tiles, unlessCancelled: batch) { waiting(bulkWaitingText($0)) }
            guard free, await CockpitRuntimeSwitchQueue.acquire(tiles, waiting: { _ in })
            else { return reportCancelledBulk(subjects, report: report) }
        } else if CockpitClaudeMigration.isRunning || !CockpitRuntimeSwitchQueue.tryAcquire(tiles) {
            return reportCancelledBulk(subjects, report: report)
        }
        defer { CockpitRuntimeSwitchQueue.release(tiles) }
        guard !cancellation.isCancelled(batch) else { return reportCancelledBulk(subjects, report: report) }
        return await CockpitRuntimeSwitchAdmission.$userInitiated.withValue(userInitiated) {
            await executeBulkRuntimeSwitch(
                subjects, changes: changes, transition: transition, userInitiated: userInitiated, batch: batch,
                began: began, authorize: authorize, report: report,
            )
        }
    }

    private func executeBulkRuntimeSwitch(
        _ subjects: [BulkRuntimeControlSubject], changes: BulkRuntimeControlRequest,
        transition: CockpitAccountSwitchTransition?, userInitiated: Bool, batch: UUID,
        began: @escaping @MainActor (BulkRuntimeControlSubject) -> Void,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
        report: @escaping @MainActor (BulkRuntimeControlReceipt) -> Void,
    ) async -> [BulkRuntimeControlReceipt] {
        let policy = CockpitGlobalStopPolicy.shared
        // Checked again after a wait: STOP or a revoked caller may have come meanwhile.
        guard let permit = policy.workPermit() else {
            return userInitiated
                ? reportBlockedBulk(subjects, reason: Self.bulkStopRefusal, report: report)
                : reportCancelledBulk(subjects, report: report)
        }
        if let refusal = bulkAuthorizationRefusal(authorize) {
            return reportBlockedBulk(subjects, reason: refusal, report: report)
        }
        CockpitClaudeMigration.begin()
        defer { CockpitClaudeMigration.end() }
        if CockpitBulkCoordinatorPause.enter() {
            // Set before the first await: a batch joining during the pause accounts on this binding.
            CockpitBulkCoordinatorPause.resumes = orchestration?.isPaused == false
            CockpitBulkCoordinatorPause.binding = orchestration?.state.settings
            await orchestration?.pause()
        }
        let cancellation = BulkRuntimeCancellation.shared
        let receipts = await BulkRuntimeControlExecutor.run(
            subjects: subjects, canContinue: {
                policy.isCurrent(permit) && (try? authorize()) != nil && !cancellation.isCancelled(batch)
            },
            userInitiated: userInitiated,
            maxConcurrent: userInitiated ? CockpitRuntimeSwitchQueue.maxConcurrentTiles : 1,
            began: began,
            apply: { subject in
                try await applyBulkSubject(
                    subject, changes: changes, permit: permit, transition: transition, authorize: authorize,
                )
            },
            report: report,
        )
        guard CockpitBulkCoordinatorPause.leave() else { return receipts }
        // The resumed evaluation loop is automatic; it must not inherit this manual batch's admission.
        await CockpitRuntimeSwitchAdmission.$userInitiated.withValue(nil) {
            await restoreBulkCoordinator(
                wasRunning: CockpitBulkCoordinatorPause.resumes, binding: CockpitBulkCoordinatorPause.binding,
                permit: permit,
            )
        }
        return receipts
    }

    private func applyBulkSubject(
        _ subject: BulkRuntimeControlSubject, changes: BulkRuntimeControlRequest, permit: CockpitGlobalStopPermit,
        transition: CockpitAccountSwitchTransition?,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws -> BulkRuntimeControlReceipt {
        switch subject {
        case let .session(id):
            let bindingOnly = await stoppedTileTakesBindingOnly(id, changes: changes)
            return try await withBulkRuntimeAwake(id, changes: changes, bindingOnly: bindingOnly) {
                try await applyBulkSession(
                    id, changes: changes, permit: permit, transition: transition, bindingOnly: bindingOnly,
                    authorize: authorize,
                ) {
                    Self.accountForBulkModelChoice(
                        &CockpitBulkCoordinatorPause.binding, current: orchestration?.state.settings,
                    )
                }
            }
        case .coordinator:
            guard orchestration?.state.settings == CockpitBulkCoordinatorPause.binding else {
                throw NativeControlError("Die Koordinator-Konfiguration wurde inzwischen geändert.")
            }
            let receipt = try await applyBulkCoordinator(changes, permit: permit)
            if receipt.outcome == .applied {
                CockpitBulkCoordinatorPause.binding = orchestration?.state.settings
            }
            return receipt
        }
    }

    private func restoreBulkCoordinator(
        wasRunning: Bool, binding: OrchestrationSettings?, permit: CockpitGlobalStopPermit,
    ) async {
        guard wasRunning, CockpitGlobalStopPolicy.shared.isCurrent(permit), !Task.isCancelled,
              !CockpitRunningSessionMemory.isOrchestrationPausedByUser,
              orchestration?.notice == nil,
              orchestration?.state.settings == binding else { return }
        // A failure notice belongs to its pause; the batch must not clear it by resuming.
        await orchestration?.resume()
    }

    var bulkRuntimeSessions: [WorkspaceSession] {
        BulkRuntimeControlScope.eligible(
            workspaceSessions, openIDs: Set(workspaceTiles.visibleSessions(in: workspaceSessions).map(\.id)),
            runningIDs: Set(workspaceSessions.filter { runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true }
                .map(\.id)),
        )
    }

    static let bulkStopRefusal = "GlobalSTOP ist aktiv; nichts umgestellt."

    /// The caller's own refusal, by name; it used to read "Sammelwechsel läuft bereits" as well.
    private func bulkAuthorizationRefusal(_ authorize: @MainActor @Sendable () throws -> Void) -> String? {
        do {
            try authorize()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func reportBlockedBulk(
        _ subjects: [BulkRuntimeControlSubject], reason: String, report: (BulkRuntimeControlReceipt) -> Void,
    ) -> [BulkRuntimeControlReceipt] {
        let receipts = subjects.map { BulkRuntimeControlReceipt(subject: $0, outcome: .failed(reason)) }
        receipts.forEach(report)
        return receipts
    }

    private func reportCancelledBulk(
        _ subjects: [BulkRuntimeControlSubject], report: (BulkRuntimeControlReceipt) -> Void,
    ) -> [BulkRuntimeControlReceipt] {
        let receipts = subjects.map { BulkRuntimeControlReceipt(subject: $0, outcome: .cancelled) }
        receipts.forEach(report)
        return receipts
    }

    func bulkWaitingText(_ held: Set<SessionID>) -> String {
        let names = workspaceSessions.filter { held.contains($0.id) }.map { "\($0.project) · \($0.session)" }
        if names.isEmpty {
            return "Eingereiht: wartet auf den laufenden Wechsel oder Turnende."
        }
        return "Eingereiht: wartet auf den laufenden Wechsel von \(names.joined(separator: ", "))."
    }

    func bulkReceiptText(_ receipt: BulkRuntimeControlReceipt) -> String {
        let name: String = switch receipt.subject {
        case let .session(id): workspaceSessions.first { $0.id == id }.map { "\($0.project) · \($0.session)" }
            ?? id.rawValue.uuidString
        case .coordinator: "Koordinator"
        }
        let result: String = switch receipt.outcome {
        case .unchanged: "unverändert"
        case .applied: CockpitGlobalStopPolicy.shared.isStopped
            ? "Konfiguration gespeichert; bleibt gestoppt." : "Wechselpfad abgeschlossen"
        case let .failed(message): message
        case let .unconfirmed(message): "Ergebnis unbestätigt: \(message)"
        case .cancelled: "nicht ausgeführt (gestoppt oder abgebrochen)"
        }
        return "\(name): \(result)."
    }
}

extension CockpitRootView {
    func resetBulkRuntimeSwitch() {
        bulkRuntimeSelection = nil
        bulkRuntimeProvider = nil
        claudeMigrationContinuationInstruction = ""
    }

    var bulkProjectLeadSessionIDs: Set<SessionID> {
        let settings = orchestration?.state.settings
        return Set((settings?.projectLeads ?? []).map(\.sessionID)
            + (settings?.projectLeadAssignments ?? []).compactMap { $0.provisioning?.sessionID })
    }

    var bulkRuntimeSwitchSheet: some View {
        let deepSeek = Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id))
        return RuntimeBulkSwitchSheet(
            sessions: bulkRuntimeSessions,
            providers: RuntimeProviderCatalog.entries(
                codexAccounts: accountController.accounts.filter(\.status.permitsSessionCreation)
                    .map { .init(id: $0.id, name: $0.alias) },
                deepSeekAccountIDs: deepSeek,
                claudeAccounts: ClaudeAccountsController.shared.accounts.map { .init(id: $0.id, name: $0.alias) },
            ),
            deepSeekAccountIDs: deepSeek, initialSelection: bulkRuntimeSelection, initialProvider: bulkRuntimeProvider,
            coordinatorAccountID: orchestration?.state.settings.orchestratorAccountID,
            projectLeadSessionIDs: bulkProjectLeadSessionIDs,
            loadModels: loadRuntimeModels, requestStop: { requestGlobalStopConfirming(from: .bulkSheet) },
            operation: bulkRuntimeOperation,
            switchSessions: startBulkRuntimeOperation,
        )
    }
}
