import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature

/// The user's iPhone instruction to a Claude tile in its turn. Typed, it waited for the turn's end
/// (24.10.2026: "Wie ist die url?" to a seifenkistenrennen-nbg worker went in after 54 minutes,
/// rosenhof-nuernberg after 17). Codex steers the active turn natively; Claude takes it over the tile's
/// own socket in the running turn. A tile out of view is never typed into while it works: an invisible
/// permission prompt would take the paste's Return as consent.
@MainActor
enum CockpitClaudeCompanionTurnRelay {
    static let header = "[iPhone-Nachricht des Nutzers, vom Cockpit weitergereicht] "
    /// Intent and process pairs without a socket or whose inbox refused it: that process keeps the typed
    /// path; a restarted process gets another try.
    static var unavailable = Set<String>()
    /// A held or unconfirmed relay is read back this often, this far apart, until it shows delivered.
    static let followUps = 30
    static let followUpInterval: Duration = .seconds(20)

    static let scopes: Set<String> = [
        CockpitCompanionQueuedInstructions.directScope, CockpitCompanionQueuedInstructions.authorizationScope,
    ]

    static func key(_ intentID: String, process: String) -> String {
        intentID + "|" + process
    }

    static func relays(
        _ receipt: NativeInstructionReceipt, sender: String, claude: Bool, api: Bool, working: Bool, process: String,
    ) -> Bool {
        claude && !api && working && receipt.phase == .waiting && sender == SessionInputSender.user.rawValue
            && scopes.contains(receipt.authorizationScope ?? "")
            && !unavailable.contains(key(receipt.intentID, process: process))
    }

    /// What the journal records for each outcome; nil: nothing went out, the typed path takes it.
    static func phase(after outcome: SessionRelayOutcome) -> (NativeInstructionReceipt.Phase, String)? {
        switch outcome {
        case .delivered: (.accepted, "Im laufenden Turn über den eigenen Kanal der Claude-Kachel zugestellt.")
        case .held: (.submitted, "Claude Code hält die Nachricht in der Kachel zur Freigabe.")
        case .unconfirmed: (.unknown, "Über den Kanal gesendet, aber nicht bestätigt; kein erneuter Versand.")
        case .unavailable, .notYet: nil
        }
    }

    /// Only a relay still open since this send may be settled by its later delivery.
    static func settles(_ current: NativeInstructionReceipt?, sent: NativeInstructionReceipt) -> Bool {
        guard let current, [.submitted, .unknown].contains(current.phase) else { return false }
        return current.receiptID == sent.receiptID && current.sendingAt == sent.sendingAt
            && current.target == sent.target
    }
}

extension CockpitRootView {
    /// True when the instruction went out over the socket; false leaves it waiting for the typed path.
    func relayCompanionInstructionInTurn(_ record: NativeInstructionRecord, session: WorkspaceSession) async throws
        -> Bool {
        let receipt = record.receipt, intentID = receipt.intentID, journal = NativeInstructionJournal.shared
        // A stop refuses the socket too; that is no lack of a channel.
        guard CockpitGlobalStopPolicy.shared.workPermit() != nil,
              let pid = runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier else { return false }
        let process = CockpitRefusingInboxes.key(pid)
        guard CockpitClaudeCompanionTurnRelay.relays(
            receipt, sender: record.senderIdentifier, claude: session.isClaudeSession,
            api: ClaudeAccountsController.shared.isAPI(session.accountID),
            working: ClaudeActivityMonitor.shared.working.contains(session.id), process: process,
        ), let scope = receipt.authorizationScope, let check = journal.authorizations[scope],
        case .ready = await check(receipt), journal.records[intentID]?.receipt == receipt,
        await Self.matchesNativeTarget(receipt, actual: nativeInstructionTarget(session)),
        !scopeStopped(session) else { return false }
        try await requireBoundCompanionInstructionExecution(receipt)
        let sending = try await journal.transition(intentID, to: .sending, observedThreadID: session.threadID)
        let outcome = await relayOverOwnChannel(
            CockpitClaudeCompanionTurnRelay.header + record.text, sender: .user, to: session,
            name: ClaudeCockpitRelay.companionUserName,
            whenPending: { sent, tile in followCompanionRelay(intentID, sent: sent, tile: tile) },
        )
        guard let (phase, detail) = CockpitClaudeCompanionTurnRelay.phase(after: outcome) else {
            if outcome == .unavailable, CockpitGlobalStopPolicy.shared.workPermit() != nil {
                CockpitClaudeCompanionTurnRelay.unavailable.insert(
                    CockpitClaudeCompanionTurnRelay.key(intentID, process: process),
                )
            }
            _ = try await journal.returnUnsent(intentID, expected: sending, redelivery: false, detail: detail(outcome))
            return false
        }
        try await journal.transition(intentID, to: phase, detail: detail, observedThreadID: session.threadID)
        CockpitOrchestrationLog.logger.notice(
            "companion instruction relayed in turn to \(session.id.rawValue, privacy: .public)",
        )
        return true
    }

    /// The transcript shows a relay by its message ID, never as the typed text the reconciliation reads.
    private func followCompanionRelay(_ intentID: String, sent: ClaudeCockpitRelay.Sent, tile: ClaudePeerTile) {
        Task {
            var sentReceipt: NativeInstructionReceipt?
            for _ in 0 ..< CockpitClaudeCompanionTurnRelay.followUps {
                try? await Task.sleep(for: CockpitClaudeCompanionTurnRelay.followUpInterval)
                // The receipt of this very send; a later attempt has its own sending time.
                guard let original = sentReceipt ?? NativeInstructionJournal.shared.records[intentID]?.receipt,
                      [.sending, .submitted, .unknown].contains(original.phase) else { return }
                sentReceipt = original
                let delivery = await Task.detached(priority: .utility) {
                    await ClaudeCockpitRelay.awaitDelivery(sent, to: tile, timeout: .seconds(1))
                }.value
                guard delivery == .delivered else { continue }
                let current = NativeInstructionJournal.shared.records[intentID]?.receipt
                guard CockpitClaudeCompanionTurnRelay.settles(current, sent: original) else { continue }
                _ = try? await NativeInstructionJournal.shared.transition(
                    intentID, to: .accepted, detail: "Die Claude-Kachel hat die weitergereichte Nachricht angenommen.",
                    expectedReceipt: current,
                )
                return
            }
        }
    }

    private func detail(_ outcome: SessionRelayOutcome) -> String {
        outcome == .notYet ? "Die Kachel ist gerade belegt; nächster Versuch folgt."
            : "Kein eigener Kanal; wartet auf freie Eingabe."
    }
}
