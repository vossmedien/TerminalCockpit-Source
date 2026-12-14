import ClaudeCLIAdapter
import CoreDomain
import Foundation
import Observation
import OrchestrationFeature
import PersistenceAPI

/// Settles an original lead launch whose outcome stayed unknown. Only a proof that nothing was
/// created releases the reservation; a native thread that may stem from it keeps it for binding.
enum CockpitProjectLeadLaunchResolution: Equatable {
    case keep
    case release
    case threadCandidates([String])

    struct Evidence: Equatable {
        var hasSession: Bool
        var hasRuntime: Bool
        /// Threads of the account in the plan's cwd created inside `window`; nil when unreadable.
        var threadIDs: [String]?
        /// Threads whose native turn list was read and is empty: never worked, so no second lead collides.
        var turnlessThreadIDs: Set<String> = []
    }

    /// A thread/start answer can arrive after the client gave up; this grace covers that late creation.
    static let lateCreationGrace: TimeInterval = 120

    /// From the durable launch start to the recorded outcome plus grace; nil without a launch start.
    static func window(_ receipt: NativeInstructionReceipt) -> ClosedRange<Date>? {
        guard let began = receipt.launchBeganAt else { return nil }
        return began.addingTimeInterval(-2) ... max(receipt.updatedAt, began).addingTimeInterval(lateCreationGrace)
    }

    /// Our own unresolved original: never sent, never bound, no observed native identity.
    static func isUnresolved(_ record: NativeInstructionRecord, assignment: ProjectLeadAssignment) -> Bool {
        let receipt = record.receipt
        return assignment.provisioning != nil
            && receipt.authorizationScope == ProjectLeadAssignment.instructionScope
            && receipt.intentID == assignment.id.uuidString
            && receipt.target.sessionID == assignment.provisioningSessionID
            && receipt.target.projectID == assignment.projectID
            && receipt.launchPlan != nil && receipt.launchState == .unknown
            && [.waiting, .failed].contains(receipt.phase)
            && receipt.observedThreadID == nil && receipt.observedRuntimeRevision == nil
            && receipt.nativeTurnID == nil && receipt.sendingAt == nil && window(receipt) != nil
    }

    static func decide(_ receipt: NativeInstructionReceipt, evidence: Evidence, now: Date) -> Self {
        // Before the window closes a late thread could still appear; a tile or runtime is a live candidate.
        guard let window = window(receipt), now > window.upperBound,
              !evidence.hasSession, !evidence.hasRuntime, let threads = evidence.threadIDs else { return .keep }
        return Set(threads).isSubset(of: evidence.turnlessThreadIDs) ? .release : .threadCandidates(threads.sorted())
    }

    static var releasedDetail: String {
        String(
            // swiftlint:disable:next line_length
            localized: "Ursprünglicher Leadstart hat nachweislich keinen arbeitenden Thread erzeugt; verworfen, ein neuer Start ist möglich.",
            bundle: .main,
        )
    }

    static func candidateDetail(_ threads: [String]) -> String {
        let list = threads.joined(separator: ", ")
        return String(
            // swiftlint:disable:next line_length
            localized: "Ursprünglicher Leadstart hat den nativen Thread \(list) erzeugt; kein Zweitstart. Thread aus dem Verlauf öffnen und über „Bestehende Session zuordnen“ als Lead übernehmen.",
            bundle: .main,
        )
    }
}

/// In-memory read result for the lead chat; the durable state stays in the journal and assignment.
@MainActor
@Observable
final class CockpitProjectLeadLaunchCandidates {
    static let shared = CockpitProjectLeadLaunchCandidates()
    private(set) var threads: [String: [String]] = [:]
    /// An unread turn list is retried after this pause instead of being cached as a working thread.
    @ObservationIgnored private var retryAt: [String: Date] = [:]

    func set(_ ids: [String]?, for intentID: String) {
        if threads[intentID] != ids {
            threads[intentID] = ids
        }
    }

    func mayRead(_ intentID: String, now: Date) -> Bool {
        threads[intentID] == nil && (retryAt[intentID] ?? .distantPast) <= now
    }

    func retryLater(_ intentID: String, now: Date) {
        retryAt[intentID] = now.addingTimeInterval(60)
    }
}

extension CockpitRootView {
    /// Runs in the app-owned maintenance cycle for a provisioning project. Releases only a proven-empty
    /// attempt; it never launches, binds or replays anything itself.
    func resolveUnknownProjectLeadLaunch(_ assignment: ProjectLeadAssignment) async {
        guard let controller = orchestration else { return }
        let journal = NativeInstructionJournal.shared
        do {
            try await controller.validatePersistedProjectLeadProvisioning(assignment)
            guard let record = try await journal.lookup(assignment.id.uuidString),
                  CockpitProjectLeadLaunchResolution.isUnresolved(record, assignment: assignment) else { return }
            // An interrupted release already proved its original window; finish it without widening it.
            // Only this resolver fails an unknown lead-provisioning entry, so the state itself is the
            // locale-independent marker (the stored detail text is presentation only).
            if record.receipt.phase == .failed {
                return try await controller.releaseUnresolvedProjectLeadProvisioning(assignment)
            }
            let candidates = CockpitProjectLeadLaunchCandidates.shared
            guard candidates.mayRead(record.receipt.intentID, now: Date()),
                  // Local keep conditions first: no native history scan while the answer is already "keep".
                  CockpitProjectLeadLaunchResolution.decide(
                      record.receipt, evidence: unknownLeadLaunchEvidence(assignment, threads: []), now: Date(),
                  ) == .release else { return }
            let threads = try await unknownLeadLaunchThreads(record.receipt)
            var evidence = unknownLeadLaunchEvidence(assignment, threads: threads)
            // A Claude conversation has no native turn list there: one from the window stays a candidate.
            let turns = record.receipt.target.engineIdentifier == "claude"
                ? (turnless: Set<String>(), unread: false)
                : await turnlessLeadLaunchThreads(threads ?? [], receipt: record.receipt)
            evidence.turnlessThreadIDs = turns.turnless
            switch CockpitProjectLeadLaunchResolution.decide(record.receipt, evidence: evidence, now: Date()) {
            case .keep: return
            case let .threadCandidates(ids):
                // Only a confirmed turn makes the hint final; an unread turn list is read again later.
                if turns.unread {
                    candidates.retryLater(record.receipt.intentID, now: Date())
                } else {
                    candidates.set(ids, for: record.receipt.intentID)
                }
            case .release:
                try await releaseEmptyLeadLaunch(record, assignment: assignment, threads: threads ?? [])
            }
        } catch {
            // Missing or stale evidence keeps the same reservation; nothing is started here.
        }
    }

    private func releaseEmptyLeadLaunch(
        _ record: NativeInstructionRecord, assignment: ProjectLeadAssignment, threads: [String],
    ) async throws {
        let journal = NativeInstructionJournal.shared
        guard let controller = orchestration, try await journal.lookup(record.receipt.intentID) == record else {
            return
        }
        _ = try await journal.transition(
            record.receipt.intentID, to: .failed, detail: CockpitProjectLeadLaunchResolution.releasedDetail,
        )
        try await controller.releaseUnresolvedProjectLeadProvisioning(assignment)
        // A turnless thread of the attempt stays in the history untouched (not bound, not archived).
        let project = assignment.projectID.rawValue.uuidString
        let idle = threads.sorted().joined(separator: ",")
        CockpitOrchestrationLog.logger.notice(
            "project lead \(project, privacy: .public): released; turnless left: \(idle, privacy: .public)",
        )
    }

    private func unknownLeadLaunchEvidence(
        _ assignment: ProjectLeadAssignment, threads: [String]?,
    ) -> CockpitProjectLeadLaunchResolution.Evidence {
        let sessionID = assignment.provisioningSessionID
        return .init(
            hasSession: workspaceSessions.contains { $0.id == sessionID },
            hasRuntime: runtimeStore.runtime(for: sessionID) != nil, threadIDs: threads,
        )
    }

    /// Reads each thread's native turn list (`thread/turns/list`); an unreadable thread is never proven idle.
    private func turnlessLeadLaunchThreads(
        _ threads: [String], receipt: NativeInstructionReceipt,
    ) async -> (turnless: Set<String>, unread: Bool) {
        guard let commands = sessionCommands else { return ([], !threads.isEmpty) }
        var turnless = Set<String>(), unread = false
        for thread in threads {
            do {
                if try await commands.nativeTurnIDs(accountID: receipt.target.accountID, threadID: thread).isEmpty {
                    turnless.insert(thread)
                }
            } catch { unread = true }
        }
        return (turnless, unread)
    }

    /// Ends the reserved scope's retained session backend first (a no-op when absent), so no
    /// in-flight thread/start can still create a thread after this read. A Claude lead has no such
    /// backend: its CLI writes a conversation file into the account's project folder once it starts,
    /// so a folder without one from the window, with no tile, runtime or hosted process, proves nothing started.
    /// SUDE Shop (26.10.2026) stayed "Lead-Start offen" for good after a Claude start without a tile.
    /// Any other provider stays unresolved (fail closed).
    private func unknownLeadLaunchThreads(_ receipt: NativeInstructionReceipt) async throws -> [String]? {
        if receipt.target.engineIdentifier == "claude", let plan = receipt.launchPlan,
           let window = CockpitProjectLeadLaunchResolution.window(receipt) {
            // A CLI the persistent PTY host still runs may not have written its first record yet.
            guard let hosted = await Self.hostedFrontendKeys(),
                  !hosted.contains("session-" + receipt.target.sessionID.rawValue.uuidString) else { return nil }
            let configuration = ClaudeAccountsController.shared.configurationDirectory(for: receipt.target.accountID)
            let directory = URL(fileURLWithPath: plan.workingDirectory)
            return await Task.detached(priority: .utility) {
                ClaudeTranscriptStore.conversationIDs(
                    workingDirectory: directory, configurationDirectory: configuration, createdIn: window,
                )
            }.value
        }
        guard receipt.target.engineIdentifier == "codex", let plan = receipt.launchPlan,
              let window = CockpitProjectLeadLaunchResolution.window(receipt),
              let commands = sessionCommands,
              let closing = orchestrationConnector as? any OrchestrationSessionTerminating else { return nil }
        try await SessionServerCloseRetry.run {
            try await closing.closeSession(accountID: receipt.target.accountID, sessionID: receipt.target.sessionID)
        }
        return try await commands.nativeThreadIDs(
            accountID: receipt.target.accountID, workingDirectory: plan.workingDirectory, createdIn: window,
        )
    }
}
