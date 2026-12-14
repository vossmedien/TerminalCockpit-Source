import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    func registerManagedRestoreContext(
        _ context: OrchestrationSessionContext, session: WorkspaceSession, threadID: String,
        selecting: Bool, controller: OrchestrationController,
        authorize: (@MainActor @Sendable () throws -> Void)?, deferred: Bool,
    ) async {
        guard !deferred else { return }
        await registerManagedContext(
            context, session: session, threadID: threadID, selecting: selecting, controller: controller,
            stillCurrent: { authorize.map { (try? $0()) != nil } ?? true },
        )
    }

    /// Runs after the final old-generation check and owned launch, before context publication.
    func completeRestoreBeforeSupervision(
        _ outcome: WorkspaceRestoreOutcome, beforeSupervision: (@MainActor (WorkspaceSession) async -> Bool)?,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)?, permit: CockpitGlobalStopPermit,
    ) async -> Bool {
        guard case let .restored(restored) = outcome, let beforeSupervision else { return true }
        let completed = await beforeSupervision(restored)
        return completed && CockpitGlobalStopPolicy.shared.isCurrent(permit) && (stillWanted?(restored) ?? true)
    }

    /// Both authority paths use the original restore. Only its owned launch may finish a park.
    func performAutoParkRestore(
        _ proof: CockpitAutoParkProof, owner: CockpitAutoParkProof.Owner, target: WorkspaceSession,
        authorize: @escaping @MainActor @Sendable (CockpitAutoParkProof) async throws -> Void,
        check: @escaping @MainActor @Sendable (CockpitAutoParkProof) throws -> Void,
    ) async throws {
        try await authorize(proof)
        try check(proof)
        let runtime = try autoParkInputRuntime(target)
        let inputGeneration = runtime.lifecycle.userInputGeneration
        let replacement = WorkspaceSessionReplacementReceipt()
        let claimed = try CockpitScopeStopLatch.shared.beginAutoParkRestore(proof, owner: owner)
        defer { CockpitScopeStopLatch.shared.holdAutoParkRestore(claimed) }
        let validate: @MainActor @Sendable () throws -> Void = {
            let current = try currentAutoParkRestore(claimed)
            try check(current)
            guard runtimeStore.runtime(for: target.id) === runtime,
                  runtime.lifecycle.userInputGeneration == inputGeneration,
                  CockpitSessionReopenControl.recoveryProcessIsCurrent(
                      target, runtime: runtime, wasRunning: false, previousPID: nil, previousBirth: nil,
                      receipt: replacement,
                  ) else {
                throw CockpitExternalNoteAdmission.waiting(
                    "AUTO_PARK_ORIGINAL_RUNTIME_CHANGED: Die ursprüngliche Laufzeit oder Eingabe wurde geändert.",
                )
            }
        }
        let authorizeLaunch: @MainActor @Sendable () async throws -> Void = {
            try await authorize(currentAutoParkRestore(claimed))
            try validate()
        }
        try await completeOriginalAutoParkRestore(
            target, claimed: claimed, runtime: runtime, replacement: replacement,
            authorize: authorizeLaunch, validate: validate,
        )
    }

    private func currentAutoParkRestore(_ claimed: CockpitAutoParkProof) throws -> CockpitAutoParkProof {
        guard let current = CockpitScopeStopLatch.shared.autoPark(for: claimed.binding.sessionID),
              current.generation == claimed.generation, current.owner == claimed.owner,
              [.restoring, .restored].contains(current.phase) else {
            throw CockpitExternalNoteAdmission.rejected(
                "AUTO_PARK_RESTORE_CLAIM_CHANGED: Die ursprüngliche Parkgeneration oder ihr Eigentümer wurde geändert.",
            )
        }
        return current
    }

    private func completeOriginalAutoParkRestore(
        _ target: WorkspaceSession, claimed: CockpitAutoParkProof, runtime: WorkspaceSessionRuntime,
        replacement: WorkspaceSessionReplacementReceipt,
        authorize: @escaping @MainActor @Sendable () async throws -> Void,
        validate: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        var completionError: Error?
        let pending = target.awaitingRestoration()
        replaceWorkspaceSession(pending)
        await restore(
            pending, focusAfterRestore: false, resumes: true, recordsManualOpen: false,
            stillWanted: { candidate in claimed.matches(candidate) && (try? validate()) != nil },
            continuesRestoredWork: false, replacementReceipt: replacement, authorizeLaunch: authorize,
            beforeSupervision: { restored in
                do {
                    try await authorize()
                    let running = try runningSessionReopen(target)
                    guard replacement.confirmsOwnedLaunch(pid: running.0, birth: running.1),
                          replacement.confirmsOwnedInstructions(restored),
                          runtimeStore.runtime(for: target.id) === runtime else {
                        throw CockpitExternalNoteAdmission.waiting(
                            "AUTO_PARK_ORIGINAL_RESTORE_UNCONFIRMED: Originalstart und Quittung sind unbestätigt.",
                        )
                    }
                    try validate()
                    try CockpitScopeStopLatch.shared.finishAutoParkRestore(
                        claimed, process: .init(pid: running.0, birth: running.1),
                    )
                    return true
                } catch { completionError = error; return false }
            },
        )
        if let completionError {
            throw completionError
        }
        guard try currentAutoParkRestore(claimed).phase == .restored else {
            throw CockpitExternalNoteAdmission.waiting(
                "AUTO_PARK_ORIGINAL_RESTORE_UNCONFIRMED: Originalstart und Quittung sind unbestätigt.",
            )
        }
        // Supervision may already have invalidated the old central action. Do not reuse it here.
    }
}
