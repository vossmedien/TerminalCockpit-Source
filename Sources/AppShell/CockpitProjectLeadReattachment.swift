import ClaudeCLIAdapter
import CoreDomain
import Foundation

@MainActor
enum CockpitProjectLeadDormantReattachment {
    static let retryInterval: TimeInterval = 10
    /// A Claude lead starts a process, and `--resume` may end again at once: nothing else then
    /// stands between the waiting instruction and the next start, so a success counts here too.
    static let claudeStartInterval: TimeInterval = 120
    static var attempts: [String: Date] = [:]

    static func claim(_ intentID: String, interval: TimeInterval = retryInterval, now: Date = Date()) -> Bool {
        guard mayRetry(lastAttempt: attempts[intentID], interval: interval, now: now) else { return false }
        attempts[intentID] = now
        return true
    }

    static func clear(_ intentID: String) {
        attempts[intentID] = nil
    }

    static func mayRetry(lastAttempt: Date?, interval: TimeInterval = retryInterval, now: Date) -> Bool {
        lastAttempt.map { now.timeIntervalSince($0) >= interval } ?? true
    }
}

extension CockpitRootView {
    /// Reattach the original for a durable lead instruction; nothing else starts. Codex needs its
    /// retained terminal. A Claude lead's conversation is its own transcript, so the original resumes
    /// it, also from a closed tile. Never a new thread, Goal or replacement lead. When the transcript
    /// is gone and no handoff archive brings it back, the same tile starts that thread anew with the
    /// lead's role: nothing is left to lose, and the instruction would otherwise wait for good.
    func reconnectDormantProjectLeadIfEligible(
        _ receipt: NativeInstructionReceipt, binding: ProjectLeadBinding,
    ) async {
        guard validProjectLeadInstruction(receipt), let session = projectLeadSession(binding) else { return }
        await restoreDormantLead(session, claim: session.isClaudeSession ? nil : receipt.intentID) {
            validProjectLeadInstruction(receipt)
        }
        if !session.isClaudeSession, runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true {
            CockpitProjectLeadDormantReattachment.clear(receipt.intentID)
        }
    }

    /// The journal takes no worker report as a lead instruction, so nothing else starts a closed Claude
    /// lead for one. True while the report stays in the inbox for it: the lead starts now and claims it
    /// once it runs, like a sleeping parent. A held lead does not start, and the user hears why.
    func closedLeadKeepsReport(_ parent: SessionID) async -> Bool {
        guard let session = windowRegistry.hotSession(for: parent), session.isClaudeSession,
              runtimeStore.runtime(for: parent)?.lifecycle.isRunning != true,
              let binding = orchestration?.projectLead(for: session.projectID),
              projectLeadSession(binding)?.id == parent else { return false }
        if leadAccountHold(session) != nil {
            CockpitLeadAccountNotice.heldReports.insert(parent)
        }
        await restoreDormantLead(session, claim: nil) {
            orchestration?.projectLead(for: session.projectID) == binding
        }
        return true
    }

    /// `claim` names a retry of its own; a Claude lead shares one interval, whatever asks for it.
    func restoreDormantLead(
        _ session: WorkspaceSession, claim key: String?, stillValid: @escaping @MainActor () -> Bool,
    ) async {
        let source = RuntimeSwitchSourceBinding(session)
        guard Self.permitsDormantProjectLeadReattachment(
            stopped: scopeStopped(session),
            manuallyPaused: CockpitManualGoalPauses.holds(session),
            accountBlocked: accountHold(session.accountID) != nil,
            alreadyRunning: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
            restorationPending: Self.leadAwaitsRestoration(session),
            switchInFlight: CockpitRuntimeSwitchTransactions.held.contains(session.id),
        ) else { return }
        let claude = session.isClaudeSession
        guard CockpitProjectLeadDormantReattachment.claim(
            key ?? "claude-lead:\(session.id.rawValue.uuidString)",
            interval: claude ? CockpitProjectLeadDormantReattachment.claudeStartInterval
                : CockpitProjectLeadDormantReattachment.retryInterval,
        ) else { return }
        // A tile saved without a conversation has none to resume: it starts one.
        var startsAnew = claude && session.threadID == nil
        if claude, !startsAnew {
            startsAnew = await claudeLeadConversationGone(session)
        }
        await restore(
            session, focusAfterRestore: false, resumes: false, recordsManualOpen: false,
            stillWanted: { candidate in
                stillValid() && !scopeStopped(candidate)
                    && !CockpitManualGoalPauses.holds(candidate)
                    && accountHold(candidate.accountID) == nil
                    && !CockpitRuntimeSwitchTransactions.held.contains(candidate.id)
                    && source.isOriginal(of: candidate)
                    && windowRegistry.hotSession(for: source.sessionID).map(source.isOriginal) == true
            },
            continuesRestoredWork: startsAnew,
            existingRetainedOnly: !claude,
        )
    }

    func claudeLeadConversationGone(_ session: WorkspaceSession) async -> Bool {
        guard let conversation = session.threadID.flatMap(UUID.init(uuidString:)) else { return false }
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        let availability = await Task.detached(priority: .userInitiated) {
            ClaudeHandoffArchive.ensureTranscript(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
            )
        }.value
        if availability != .present {
            CockpitOrchestrationLog.logger.notice("""
            lead \(session.id.rawValue.uuidString, privacy: .public) conversation missing: \
            \(availability == .restored ? "restored" : "starting anew", privacy: .public)
            """)
        }
        return availability == .gone
    }

    /// A dormant lead may reattach only while nothing else drives its tile. A runtime switch is one
    /// driver: it stopped the source and starts its target itself, so a second start here would
    /// replace the switch's own process (`started` twice, 4.11.2026) and abort the switch with
    /// "Die Eingabe wird nicht mehr gebraucht."
    static func permitsDormantProjectLeadReattachment(
        stopped: Bool, manuallyPaused: Bool, accountBlocked: Bool,
        alreadyRunning: Bool, restorationPending: Bool, switchInFlight: Bool,
    ) -> Bool {
        !stopped && !manuallyPaused && !accountBlocked && !alreadyRunning && restorationPending
            && !switchInFlight
    }

    /// A Claude lead whose process ended (a closed tile) marks no restoration, yet its conversation
    /// resumes as after a restart. A failed restoration stays with the user, not a retry loop.
    static func leadAwaitsRestoration(_ session: WorkspaceSession) -> Bool {
        session.restoration == .pending || (session.isClaudeSession && session.restoration == .none)
    }
}
