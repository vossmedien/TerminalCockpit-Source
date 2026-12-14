import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    func prepareAutoParkDelivery(
        _ receipt: OrchestratorMessageReceipt, target: WorkspaceSession,
        identity: String?, permit: CockpitGlobalStopPermit?,
    ) async throws {
        guard let proof = CockpitScopeStopLatch.shared.autoPark(for: target.id) else { return }
        let note = try ExternalSessionNote.decode(receipt.request)
        if proof.owner?.requestID == receipt.request.id, proof.phase == .restored {
            return
        }
        guard [.parked, .restoring].contains(proof.phase) else { return }
        guard let permit, receipt.phase == .queued, proof.matches(target),
              let authority = try await sessionNoteAuthority(note, caller: receipt.request.caller, target: target),
              try authority.identity() == identity else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_CURRENT_PARENT_REQUIRED")
        }
        let launch = try await readAutoParkLaunch(authority)
        try requireAutoParkContext(proof, target: target, authority: authority, launch: launch, permit: permit)
        guard proof.phase == .parked, proof.owner == nil else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_RESTORE_EFFECT_UNCONFIRMED")
        }
        // Even a waiting instruction belongs to its original admission. Never reopen for a replay.
        guard try await NativeInstructionJournal.shared.lookup("external-note:" + receipt.request.id) == nil else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_NATIVE_INTENT_ALREADY_RECORDED")
        }
        try await requireAutoParkGoal(proof, target: target, note: note)
        guard try await sessionNoteAuthority(note, caller: receipt.request.caller, target: target) == authority else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_PARENT_CHANGED")
        }
        try await requireAutoParkGoal(proof, target: target, note: note)
        try requireAutoParkContext(proof, target: target, authority: authority, launch: launch, permit: permit)
        // Known gap: this digest uses the current fence ID. Only a fence key lost between this proof
        // and the native enqueue (process-only key after a restart) would make them differ; the
        // restore then waits instead of delivering. Rebuilding with a stored ID needs the intent first.
        let owner = CockpitAutoParkProof.Owner(
            requestID: receipt.request.id,
            payloadDigest: Self.nativeInstructionPayloadDigest(
                payloadIdentity: Self.externalNoteIdentity(
                    receipt.request,
                    target: target,
                    authority: identity,
                ),
                text: Self.externalNoteText(note, request: receipt.request, target: target),
            ),
        )
        try await restoreAutoPark(
            proof, owner: owner, target: target, note: note, caller: receipt.request.caller,
            authority: authority, launch: launch, permit: permit,
        )
    }

    private func restoreAutoPark(
        _ proof: CockpitAutoParkProof, owner: CockpitAutoParkProof.Owner, target: WorkspaceSession,
        note: ExternalSessionNote, caller: OrchestratorMessageCaller,
        authority: CockpitSessionNoteAuthority, launch: NativeInstructionReceipt, permit: CockpitGlobalStopPermit,
    ) async throws {
        try await performAutoParkRestore(proof, owner: owner, target: target, authorize: { current in
            try await requireAutoParkGoal(current, target: target, note: note)
            guard try await sessionNoteAuthority(note, caller: caller, target: target) == authority else {
                throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_PARENT_CHANGED")
            }
            try await requireAutoParkGoal(current, target: target, note: note)
        }, check: { current in
            try requireAutoParkContext(current, target: target, authority: authority, launch: launch, permit: permit)
        })
    }

    func autoParkInputRuntime(_ target: WorkspaceSession) throws -> WorkspaceSessionRuntime {
        guard let runtime = runtimeStore.runtime(for: target.id) else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_RUNTIME_UNAVAILABLE")
        }
        guard !runtime.lifecycle.isRunning, runtime.lifecycle.processIdentifier == nil else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_RUNTIME_NOT_STOPPED")
        }
        guard !CockpitRestoreInFlight.sessions.contains(target.id) else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_RESTORE_IN_PROGRESS")
        }
        guard ClaudeInputBox.draft(in: runtime.lifecycle.liveInputScreenText) == nil else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_COMPOSER_NOT_EMPTY")
        }
        guard CockpitWorkerLinks.shared.inputs[target.id] == nil else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_ORIGINAL_INPUT_QUEUED")
        }
        guard !CockpitSessionInputs.isDeliveringGoal(target.id) else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_GOAL_INPUT_IN_PROGRESS")
        }
        guard !NativeInstructionJournal.shared.records.values.contains(where: {
            $0.receipt.target.sessionID == target.id
                && [.waiting, .sending, .submitted, .unknown].contains($0.receipt.phase)
        }) else { throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_NATIVE_EFFECT_PENDING") }
        return runtime
    }
}
