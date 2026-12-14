import AppKit
import CockpitInboxFeature
import CodexAPI
import Combine
import CoreDomain
import Foundation
import InstructionFeature
import Observation
import OrchestrationFeature
import ProjectFeature

/// File and native-turn signals wake the existing dispatcher. No timer and no model polling.
@MainActor
enum CockpitLeadHandbackObservation {
    static var files: Task<Void, Never>?
    static var native: Task<Void, Never>?
    static var monitor: InstructionDirectoryMonitor?
    static var wake: AnyCancellable?
    static var controller: ObjectIdentifier?
    static var consumer: (@MainActor () async -> Void)?
    static var consuming: Task<Void, Never>?
    static var dirty = false
    static var snapshot: DelegationCompletionObservation?
    static var observesJournal = false
    static var lastJournalDigest: JournalDigest?
    static var receipts: [LeadHandbackReceipt] = []
    /// Report digest → the failure attention this app run last surfaced. While it is the stored
    /// attention, the delivery-owner note must not replace it: both writers alternating rewrote the
    /// receipt on every pass, and each write woke this consumer again (1691: a pass every ~2 s).
    static var surfacedFailures: [String: String] = [:]
    /// A failed or settled handback with unchanged receipt and facts waits 10 s doubling to 5 min: 55 stuck handbacks
    /// re-ran their whole authority chain on every pass, up to 6.3 % of the main thread (build 2037, TC#180).
    static var retries = LeadHandbackRetryBackoff()

    static func signal() {
        dirty = true
        guard consuming == nil else { return }
        consuming = Task {
            // Coalesce actual event bursts; this schedules no periodic status/model work.
            try? await Task.sleep(for: .milliseconds(150))
            repeat {
                dirty = false
                await consumer?()
            } while dirty && !Task.isCancelled
            consuming = nil
        }
    }

    static func permitsClosure(_ id: SessionID) -> Bool {
        let known: Set<String> = CockpitWorkerLinks.shared.links[id].map { [$0.delegationID] } ?? []
        return snapshot?.permitsClosure(for: id, knownDelegations: known) == true
    }

    static func observeJournal() {
        if lastJournalDigest == nil {
            lastJournalDigest = journalDigest(
                NativeInstructionJournal.shared.records,
                hasReceipts: !receipts.isEmpty,
            )
        }
        withObservationTracking {
            _ = NativeInstructionJournal.shared.records
        } onChange: {
            Task { @MainActor in
                handleJournalChange()
            }
        }
    }
}

extension CockpitRootView {
    /// A resumed original session may finish its correction in a later, already authorized native turn.
    /// Read only confirmed journal turns, never arbitrary history/latest text or uncertain deliveries.
    func laterLeadHandbackResult(
        after original: NativeInstructionRecord, report: String, role: String,
    ) async throws -> CodexNativeTurnResult? {
        let candidates = NativeInstructionJournal.shared.records.values.filter {
            $0.receipt.target.sessionID == original.receipt.target.sessionID
                && $0.receipt.target.accountID == original.receipt.target.accountID
                && $0.receipt.target.threadID == original.receipt.target.threadID
                && $0.receipt.queuedAt > original.receipt.queuedAt
                && [.accepted, .resultSubmitted, .verified].contains($0.receipt.phase)
                && $0.receipt.nativeTurnID != nil && $0.receipt.nativeTurnID != original.receipt.nativeTurnID
                && [
                    "lead-handback",
                    "session-note",
                    "external-note",
                    ProjectLeadBinding.instructionScope,
                    ProjectLeadBinding.userInstructionScope,
                ].contains($0.receipt.authorizationScope)
        }.sorted { $0.receipt.queuedAt > $1.receipt.queuedAt }
        var seen: Set<String> = []
        for record in candidates {
            guard let turn = record.receipt.nativeTurnID, seen.insert(turn).inserted,
                  let result = try await leadHandbackNativeResult(record), result.status == .completed,
                  result.answerCoverage == .explicitFinal, !result.answerClipped, let text = result.answer,
                  text.contains("[cockpit-\(role)-handback:v1]") else { continue }
            if Self.matchesLaterHandback(text, report: report, role: role) {
                return result
            }
        }
        return nil
    }

    private static func matchesLaterHandback(_ text: String, report: String, role: String) -> Bool {
        if role == "lead" {
            return (try? LeadHandbackEnvelope.decode(
                text, role: role, as: LeadHandbackDecision.self, matching: { $0.reportDigest == report },
            )) != nil
        }
        return (try? LeadHandbackEnvelope.decode(
            text, role: role, as: LeadHandbackWorkerUpdate.self, matching: { $0.reportDigest == report },
        )) != nil
    }

    /// A handback uses only the original retained backend, including for a busy original worker.
    /// Missing/uncertain original endpoints wait; this never creates a backend or types into its TUI.
    func nativeLeadHandbackContext(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
    ) async throws -> OrchestrationSessionContext {
        guard case .ready = await leadHandbackReadiness(record.receipt), !session.isClaudeSession,
              let controller = orchestration else { throw SessionInputNotReady() }
        if let context = controller.currentContext(forSession: session.id), !context.usesTerminalInput {
            return context
        }
        guard let connector = orchestrationConnector, let commands = sessionCommands,
              let thread = session.threadID, let runtime = runtimeStore.runtime(for: session.id),
              runtime.lifecycle.isRunning, let process = runtime.lifecycle.existingProcessIdentity
        else { throw SessionInputNotReady() }
        let binding = RuntimeSwitchSourceBinding(session)
        let validate: @MainActor @Sendable () throws -> Void = {
            guard orchestration === controller,
                  workspaceSessions.contains(where: { RuntimeSwitchSourceBinding($0) == binding }),
                  runtimeStore.runtime(for: session.id) === runtime, runtime.lifecycle.isRunning,
                  runtime.lifecycle.existingProcessIdentity == process,
                  NativeInstructionJournal.shared.records[record.receipt.intentID]?.receipt == record.receipt
            else { throw SessionInputNotWanted() }
            try requireExternalNoteAllowed(session, allowManagedChat: isProjectLeadTile(session.id))
        }
        try validate()
        guard let connection = try await connector.existingTerminalConnection(
            accountID: session.accountID, sessionID: session.id, historyAccountID: session.effectiveHistoryAccountID,
        ), connection.preservesSessionOnDetach else { throw SessionInputNotReady() }
        try validate()
        let context = try await orchestrationContext(
            for: session, threadID: thread, runtimeIdentifier: connection.runtimeIdentifier,
            permissions: session.permissions, connector: connector, commands: commands,
            authorize: validate, existingRetainedOnly: true,
        )
        guard case .ready = await leadHandbackReadiness(record.receipt) else { throw SessionInputNotReady() }
        try validate()
        await registerManagedContext(
            context, session: session, threadID: thread, selecting: false, controller: controller,
            stillCurrent: { (try? validate()) != nil },
        )
        try validate()
        return context
    }

    func configureLeadHandbackObservation() {
        guard let orchestration else { return }
        configureNativeInstructionAuthorization(namespace: "lead-handback") { await leadHandbackReadiness($0) }
        CockpitLeadHandbackObservation.consumer = { await consumeLeadHandbacks() }
        if !CockpitLeadHandbackObservation.observesJournal {
            CockpitLeadHandbackObservation.observesJournal = true
            CockpitLeadHandbackObservation.observeJournal()
        }
        if CockpitLeadHandbackObservation.files == nil {
            installLeadHandbackFileSignals()
        }
        let identity = ObjectIdentifier(orchestration)
        guard CockpitLeadHandbackObservation.controller != identity else { return }
        CockpitLeadHandbackObservation.controller = identity
        CockpitLeadHandbackObservation.native?.cancel()
        CockpitLeadHandbackObservation.native = Task {
            for await event in await orchestration.leadHandbackEvents() {
                guard !Task.isCancelled else { return }
                if CockpitLeadHandbackObservation.retryNow(after: event) {
                    CockpitLeadHandbackObservation.signal()
                }
            }
        }
        CockpitLeadHandbackObservation.signal() // Cold restart consumes persisted work without a new report.
    }

    private func installLeadHandbackFileSignals() {
        CockpitLeadHandbackObservation.files = Task {
            let directory = DelegationInbox.standard.directory
            do {
                try await Task.detached(priority: .utility) {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                }.value
            } catch {
                CockpitLeadHandbackObservation.files = nil
                orchestration?.reportConnectionError(error)
                return
            }
            let monitor = InstructionDirectoryMonitor(paths: [directory.path])
            CockpitLeadHandbackObservation.monitor = monitor
            let events = monitor.events()
            // Watched from here on; one bump makes every control slot read what changed before.
            CockpitInboxSignal.isLive = true
            CockpitInboxSignal.bump()
            defer { CockpitInboxSignal.isLive = false }
            for await _ in events {
                guard !Task.isCancelled else { return }
                CockpitInboxSignal.bump()
                // Throttled to 1 s per slot: its own report writes wake this monitor again.
                CockpitControlSlots.run("worker-reports", defersToInteraction: false) { await runWorkerReportCycle() }
                CockpitLeadHandbackObservation.signal()
            }
        }
        CockpitLeadHandbackObservation.wake = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification).sink { _ in
                Task { @MainActor in
                    CockpitInboxSignal.bump()
                    CockpitLeadHandbackObservation.retryAllNow()
                    CockpitLeadHandbackObservation.signal()
                }
            }
    }

    private func consumeLeadHandbacks() async {
        guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
        do {
            let snapshot = try await DelegationInbox.standard.completionObservation(), handbacks = snapshot.handbacks
            CockpitLeadHandbackObservation.receipts = handbacks
            CockpitLeadHandbackObservation.snapshot = snapshot
            let observation = CockpitLeadHandbackObservation.self
            let records = NativeInstructionJournal.shared.records
            let gate = leadHandbackGateKey()
            let inputs = CockpitLeadHandbackObservation.fingerprintInputs(
                handbacks, sessions: workspaceSessions,
                rebind: { try? reboundLeadHandback($0) },
                projectLead: { orchestration?.projectLead(for: $0) },
            )
            let prepared = await Task.detached(priority: .utility) {
                let activity = observation.threadActivity(records)
                return inputs.map { input in
                    let fingerprint = observation.computeRetryFingerprint(
                        input, records: records, activity: activity,
                    ) + "#" + gate
                    return (digest: input.receipt.reportDigest, receipt: input.receipt, fingerprint: fingerprint)
                }
            }.value
            guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
            let byDigest = Dictionary(prepared.map { ($0.digest, ($0.receipt, $0.fingerprint)) }) { first, _ in first }
            await observation.consume(handbacks) { observed in
                byDigest[observed.reportDigest] ?? (observed, "#" + gate)
            } run: { receipt in
                try await consumeLeadHandback(receipt)
            } surface: { receipt, reason in
                await surfaceLeadHandbackAttention(receipt, reason: reason)
            }
            deliverQueuedInputs()
        } catch {
            CockpitLeadHandbackObservation.snapshot = nil
            orchestration?.reportConnectionError(error)
        }
    }

    private func leadHandbackGateKey() -> String {
        orchestration.map {
            "\($0.workAllowed())/\($0.isPaused)/\($0.state.settings.enabled)/\($0.state.settings.mode)"
        } ?? "-"
    }

    func surfaceLeadHandbackAttention(_ receipt: LeadHandbackReceipt, reason: String) async {
        let message = "Owner \(receipt.lead.identity.sessionID.rawValue): Originalabnahme \(receipt.delegationID) "
            + "fortsetzen; \(String(reason.prefix(800))). Nächste Aktion: "
            + (receipt.decision?.nextAction ?? "Entscheidung mit cockpit_lead_decision hinterlegen (delegation_id "
                + "\(receipt.delegationID), source_revision \(receipt.sourceRevision)).")
        CockpitLeadHandbackObservation.surfacedFailures[receipt.reportDigest] = message
        try? DelegationInbox.standard.recordLeadHandbackFollowup(
            digest: receipt.reportDigest, origin: receipt.origin, attention: message,
        )
        if receipt.decision != nil {
            // A recorded decision stays the package's state; a forwarding problem never reverts it.
            await projectLeadHandbackDecision(receipt)
        } else if let package = orchestration?.state.workPackages.first(where: {
            $0.sourceReferences.contains("worker-report-sha256:" + receipt.reportDigest)
        }), package.statusReason != message {
            _ = await orchestration?.recordLeadHandbackTaskDecision(
                packageID: package.id, expectedRevision: package.revision, reportDigest: receipt.reportDigest,
                sourceRevision: receipt.sourceRevision, lead: package.owner, accepted: false,
                reason: message, evidence: ["worker-report-sha256:" + receipt.reportDigest],
            )
        }
    }
}
