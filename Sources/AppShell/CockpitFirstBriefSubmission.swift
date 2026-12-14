import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// A worker's first brief counts as typed only on proof: its transcript record or the hook's receipt. An
/// empty input line after Return is none: Claude dropped such a Return, the brief was marked typed and then
/// stood as "[Pasted text …]" in the composer for good (aa14381b, TC#153). Return follows only onto its own
/// paste in the composer, until the proof comes (`CockpitClaudeSupervision.confirm`).
extension CockpitRootView {
    static func requiresSubmissionProof(_ session: WorkspaceSession, _ receipt: NativeInstructionReceipt) -> Bool {
        session.isClaudeSession && NativeInstructionReceipt.firstBriefScopes.contains(receipt.authorizationScope ?? "")
    }

    /// The transcript record binds the brief; for a first brief the hook's receipt also proves it arrived.
    func nativeInstructionSubmitted(
        _ typed: String, session: WorkspaceSession, _ receipt: NativeInstructionReceipt,
    ) async -> Bool {
        let intentID = receipt.intentID
        if await reconcileNativeInstruction(intentID) {
            return true
        }
        guard Self.requiresSubmissionProof(session, receipt) else { return false }
        return await Self.briefAcknowledged(intentID, typed: typed, tile: session.id)
    }

    /// Claude's hook wrote its receipt for this brief since its send began: it reached Claude, also when
    /// queued behind a turn; the transcript record binds the turn later (`CockpitUndeliveredBriefs`).
    static func briefAcknowledged(_ intentID: String, typed: String, tile: SessionID) async -> Bool {
        guard let receipt = NativeInstructionJournal.shared.records[intentID]?.receipt, receipt.phase == .sending,
              let since = receipt.sendingAt else { return false }
        let directory = CockpitUndeliveredBriefs.hookDirectory
        return await Task.detached(priority: .utility) {
            ClaudePromptAcknowledgement.find(typed, tile: tile.rawValue, since: since, directory: directory) != nil
        }.value
    }

    /// Whether a Return took the input. `proven`: the caller's receipt check, nil without one. An empty
    /// input line counts only where no proof is required.
    static func submitted(proven: Bool?, screen: String, fenced: Bool, requiresProof: Bool) -> Bool {
        if proven == true {
            return true
        }
        guard !requiresProof else { return false }
        return (proven == nil || fenced) && ClaudeInputBox.hasSubmitted(in: screen)
    }
}
