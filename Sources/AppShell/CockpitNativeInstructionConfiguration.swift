import CodexRuntime
import CoreDomain
import CryptoKit
import Foundation
import OrchestrationFeature
import PersistenceAPI
import SessionFeature

public extension CockpitRootView {
    func configureNativeInstructionPersistence(_ persistence: any NativeInstructionPersistence) async {
        do {
            try await NativeInstructionJournal.shared.configure(persistence)
            CockpitResourceComposition.shared.inputJournalReady = true
            await recoverPlannedWorkerLaunches()
            CockpitWorkerLinks.shared.restoreNativeInputs()
        } catch {
            CockpitResourceComposition.shared.inputJournalReady = false
            CockpitOrchestrationLog.logger.error("Native instruction journal unavailable; input remains unsent")
        }
    }

    func configureNativeInstructionAuthorization(
        namespace: String = "scheduled",
        _ check: @escaping @MainActor @Sendable (NativeInstructionReceipt) async -> NativeInstructionReadiness,
    ) {
        NativeInstructionJournal.shared.authorizations[namespace] = check
    }

    func nativeInstructionReceipt(intentID: String) -> NativeInstructionReceipt? {
        NativeInstructionJournal.shared.records[intentID]?.receipt
    }

    /// A provider-specific native command may not appear as a user-message turn (e.g. /goal).
    /// The composition callback supplies actual native evidence; typing alone never calls this.
    func configureNativeInstructionAcceptance(
        namespace: String,
        _ check: @escaping @MainActor @Sendable (NativeInstructionReceipt) async -> (threadID: String, turnID: String)?,
    ) {
        NativeInstructionJournal.shared.acceptances[namespace] = check
    }

    func nativeInstructionReceipts(limit: Int = 200)
        -> [NativeInstructionReceipt] {
        NativeInstructionJournal.shared.receipts(limit: limit)
    }

    /// Both scheduler and native dispatcher hash the same unambiguous UTF-8 payload identity.
    static func nativeInstructionPayloadDigest(payloadIdentity: String, text: String) -> String {
        let data = (try? JSONEncoder().encode([payloadIdentity, text])) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    internal static func workerContractDigest(_ action: OrchestratorAction) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(action)
        return SHA256.hash(data: Data("TerminalCockpit.worker-handoff/v1\0".utf8) + data)
            .map { String(format: "%02x", $0) }.joined()
    }

    internal static func workerHandoffStatus(_ receipt: NativeInstructionReceipt) -> String {
        guard let plan = receipt.launchPlan else { return "Kein gespeicherter Workerstartvertrag." }
        let target = receipt.target
        return """
        Handoff \(receipt.intentID); Receipt \(receipt.receiptID.uuidString); Revision \(receipt.revision).
        launch=\(receipt.launchState?.rawValue ?? "unknown"); input=\(receipt.phase.rawValue).
        Session \(target.sessionID.rawValue.uuidString); Projekt \(target.projectID.rawValue.uuidString); \
        Account \(target.accountID.rawValue.uuidString); Thread \(receipt.observedThreadID ?? "unbekannt").
        CWD \(plan.workingDirectory); konfigurierte Auswahl \(plan.providerIdentifier)/\(plan.model)/\(plan
            .reasoningEffort).
        Native Runtime \(receipt.dispatchRuntimeRevision ?? "unbelegt"); Turn \(receipt.nativeTurnID ?? "unbelegt").
        Eigenes Goal: unbelegt; Initialbrief allein ist kein Goalnachweis. \
        Jev-Referenz \(plan.decisionID?.uuidString ?? "keine"): deklarierte Quelle, Anwendung unbelegt.
        """
    }

    internal func reservedWorkerIDIsAvailable(_ id: SessionID) -> Bool {
        !allWorkspaceSessions.contains { $0.id == id } && runtimeStore.runtime(for: id) == nil
            && windowRegistry.owner(of: id) == nil
    }

    internal func claimReservedWorkerID(_ id: SessionID) throws {
        guard reservedWorkerIDIsAvailable(id), windowRegistry.claim(id, for: currentWindowID) else {
            throw SessionCommandUIError.sessionOwnedByAnotherWindow
        }
    }

    internal static func plannedWorkerMatches(_ receipt: NativeInstructionReceipt, session: WorkspaceSession) -> Bool {
        plannedWorkerMismatches(receipt, session: session).isEmpty
    }

    internal func workerParentMatches(_ plan: NativeInstructionLaunchPlan) -> Bool {
        workerParentMismatches(plan).isEmpty
    }

    /// The stored plan must still belong to this provider and match the project's worker permissions.
    internal func requirePlannedWorkerStart(
        _ plan: NativeInstructionLaunchPlan, provider: WorkerProvider, project: PersistedProject,
        sessionID: SessionID,
    ) throws {
        guard workerParentMatches(plan), plan.providerIdentifier == provider.rawValue,
              plan.permissions == orchestratorWorkerPermissions(
                  for: project.id, sessionID: sessionID, provider: provider,
              ) else { throw SessionInputNotReady() }
    }

    internal func requireWorkerLaunchAuthorization(
        _ receipt: NativeInstructionReceipt, project: PersistedProject, provider: WorkerProvider,
        parent: WorkspaceSession?, permit: CockpitGlobalStopPermit,
    ) throws {
        try CockpitDelegationDeferrals.requireActiveHandoff(receipt.intentID)
        try CockpitAutonomousWorkerAuthority.require(receipt)
        try requireCompanionInstructionExecution(receipt)
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try CockpitScopeStopLatch.shared.requireAllowed(session: parent?.id, project: project.id)
        try requireScheduledInstructionPolicy(receipt)
        try requireWorkerLaunchConfiguration(receipt, project: project)
        _ = try selectedWorkerAccount(
            provider, preferring: parent, explicit: receipt.target.accountID, excluding: receipt.target.sessionID,
        )
    }

    internal func nativeTargetIsCurrent(
        _ session: WorkspaceSession, lifecycle: TerminalLifecycleController?, pid: Int32?,
    ) -> Bool {
        guard CockpitResourceComposition.shared.permitsMaterialization(session.id),
              let current = workspaceSessions.first(where: { $0.id == session.id }) else { return false }
        return current.projectID == session.projectID && current.accountID == session.accountID
            && current.threadID == session.threadID && current.path == session.path
            && current.model == session.model && current.reasoning == session.reasoning
            && current.permissions == session.permissions
            && runtimeStore.runtime(for: session.id)?.lifecycle === lifecycle && lifecycle?.processIdentifier == pid
    }

    internal func authorizeWorkerHandoff(_ receipt: NativeInstructionReceipt) async -> NativeInstructionReadiness {
        if let hold = await CockpitDelegationLaunchReconciliation.originalBriefHold(receipt) {
            return .wait(hold)
        }
        do {
            try await Task.detached(priority: .utility) {
                try CockpitDelegationDeferrals.requireActiveHandoff(receipt.intentID, permitsStarted: true)
            }.value
        } catch { return .reject("Die Delegation ist abgeschlossen oder zurückgezogen; kein Versand.") }
        do { try CockpitAutonomousWorkerAuthority.require(receipt) }
        catch { return .wait("Autonome Startfreigabe fehlt oder ist veraltet; kein Versand.") }
        do { try requireCompanionInstructionExecution(receipt) }
        catch { return .reject("Die Gerätefreigabe gilt nicht mehr; kein erneuter Versand.") }
        let session: WorkspaceSession
        switch boundWorkerSession(receipt) {
        case let .refused(readiness): return readiness
        case let .bound(bound): session = bound
        }
        guard matchingWorkerHandoff(receipt) != nil else {
            return .wait("Workerzuordnung noch offen; denselben Handoff mit bestehendem Ziel fortsetzen.")
        }
        guard !CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID) else {
            return .wait("Projekt oder Session ist gestoppt.")
        }
        do { try CockpitAccountWorkReserve.shared.requireWork(session.accountID) }
        catch { return .wait("Die Accountreserve erlaubt derzeit keine Arbeit.") }
        if questionCenter.blocksNativeInput(to: session.id) {
            return .wait("Der Worker wartet auf eine Antwort.")
        }
        return .ready
    }

    internal func matchingWorkerHandoff(_ receipt: NativeInstructionReceipt) -> WorkerHandoffBinding? {
        guard let plan = receipt.launchPlan else { return nil }
        let tile = receipt.target.sessionID
        if let link = CockpitWorkerLinks.shared.links[tile] {
            guard link.parent == plan.parentSessionID, link.projectID == receipt.target.projectID,
                  link.provider == plan.providerIdentifier, link.handoff?.intentID == receipt.intentID,
                  "worker-handoff:" + link.delegationID == receipt.intentID else { return nil }
            return link.handoff
        }
        guard plan.parentSessionID == nil,
              let worker = CockpitOrchestratorWorkers.all().first(where: { $0.value.tile == tile.rawValue }),
              worker.value.provider == plan.providerIdentifier, worker.value.worktree == plan.workingDirectory,
              worker.value.branch == plan.branch, worker.value.handoff?.intentID == receipt.intentID,
              "worker-handoff:" + worker.key == receipt.intentID else { return nil }
        return worker.value.handoff
    }

    /// Startup may bind only an already persisted exact reserved tile. It never creates a worker.
    internal func recoverPlannedWorkerLaunches() async {
        let journal = NativeInstructionJournal.shared
        for record in Array(journal.records.values) where record.receipt.launchPlan != nil {
            let receipt = record.receipt
            guard receipt.authorizationScope != ProjectLeadAssignment.instructionScope,
                  [.launching, .unknown].contains(receipt.launchState),
                  let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
                  Self.plannedWorkerMatches(receipt, session: session),
                  let plan = receipt.launchPlan, workerParentMatches(plan) else { continue }
            do {
                let target = await nativeInstructionTarget(session)
                _ = try await journal.bindPlannedLaunch(receipt.intentID, to: target)
            } catch { continue }
        }
    }

    internal func plannedWorkerReceipt(
        _ plan: NativeInstructionLaunchPlan, project: PersistedProject, accountID: AccountID, text: String,
    ) -> NativeInstructionReceipt {
        let target = NativeInstructionTarget(
            sessionID: SessionID(), projectID: project.id, accountID: accountID, threadID: nil,
            engineIdentifier: plan.providerIdentifier == "claude" ? "claude" : "codex", runtimeRevision: nil,
        )
        var receipt = NativeInstructionReceipt(
            receiptID: UUID(), intentID: plan.handoffID,
            payloadDigest: Self.nativeInstructionPayloadDigest(payloadIdentity: plan.contractDigest, text: text),
            target: target, queuedAt: Date(), updatedAt: Date(), phase: .waiting, launchPlan: plan,
        )
        receipt.authorizationID = plan.handoffID
        receipt.authorizationScope = "worker-handoff"
        return receipt
    }

    internal func nativeInstructionTarget(_ session: WorkspaceSession) async -> NativeInstructionTarget {
        let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
        let pid = lifecycle?.processIdentifier
        let revision: String? = if let pid {
            await NativeProcessRevision.capture(processIdentifier: pid)
        } else {
            nil
        }
        return .init(
            sessionID: session.id, projectID: session.projectID, accountID: session.accountID,
            threadID: session.threadID, engineIdentifier: session.isClaudeSession ? "claude" : "codex",
            runtimeRevision: nativeTargetIsCurrent(session, lifecycle: lifecycle, pid: pid) ? revision : nil,
        )
    }
}

extension CockpitRootView {
    static func matchesNativeSession(_ receipt: NativeInstructionReceipt, actual: WorkspaceSession) -> Bool {
        let expected = receipt.target
        return expected.sessionID == actual.id && expected.projectID == actual.projectID
            && expected.accountID == actual.accountID
            && expected.engineIdentifier == (actual.isClaudeSession ? "claude" : "codex")
            && (receipt.launchPlan == nil || plannedWorkerMatches(receipt, session: actual))
            && (expected.threadID ?? receipt.observedThreadID).map { $0 == actual.threadID } != false
    }
}
