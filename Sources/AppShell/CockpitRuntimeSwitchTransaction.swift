import AccountRuntimeAdapter
import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature

extension RuntimeSwitchIntent {
    var inputID: String {
        requestID.uuidString + ":" + source.id.rawValue.uuidString
    }
}

@MainActor
enum CockpitRuntimeSwitchTransactions {
    static let coordinator = RuntimeSwitchCoordinator(store: RuntimeSwitchTransactionStore.shared)
    static var held = Set<SessionID>()
    /// Switches running in this app now; their journal is theirs, never settled from outside.
    static var live: Set<SessionID> {
        Set(liveRequests.keys)
    }

    /// The request each live switch runs: only its own checks pass its hold from a foreign task (#162).
    static var liveRequests: [SessionID: UUID] = [:]
    static var bootstrapped = false
    /// The launch hold skipped the restart rollback; its release runs it once.
    static var rollbackDeferred = false
    static var inputAuthorizations: [String: @MainActor () throws -> Void] = [:]
    @TaskLocal static var requestID: UUID?
    @TaskLocal static var executing: SessionID?

    static func permitsRestore(_ id: SessionID) -> Bool {
        executing == id || (bootstrapped && !held.contains(id))
    }
}

extension CockpitRootView {
    func performTransactionalRuntimeSwitch(
        _ source: WorkspaceSession, from current: SessionRuntimeTarget, to target: SessionRuntimeTarget,
        options: RuntimeSwitchOptions,
        transition: CockpitAccountSwitchTransition? = nil,
        modelAuthorization: CockpitModelSwitchAuthorization? = nil,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        guard let reference = source.persistedReference else { throw RuntimeSwitchSourceError.missingThread }
        try CockpitNativeThreadMutation.begin(source.id)
        defer { CockpitNativeThreadMutation.end(source.id) }
        let intent = RuntimeSwitchIntent(
            requestID: CockpitRuntimeSwitchTransactions.requestID ?? UUID(), source: reference,
            sourceTarget: current, target: target, turnPolicy: options.policy,
            sourceWasRunning: runtimeStore.runtime(for: source.id)?.lifecycle.isRunning == true,
            activatesTarget: !options.leavesTargetStopped,
        )
        try requireRuntimeSwitchOutsideAccountLimit(intent, source: source)
        let sourceProcess = runtimeStore.runtime(for: source.id)?.lifecycle.processIdentifier
        let adapter = CockpitRuntimeSwitchAdapter(
            root: self, source: source, transition: transition, modelAuthorization: modelAuthorization,
            check: { [self] in
                try authorize()
                try requireRuntimeSwitchTargetUnlimited(source.id, sourceProcess: sourceProcess)
            },
        )
        defer { CockpitRuntimeSwitchTransactions.inputAuthorizations[intent.inputID] = nil }
        CockpitRuntimeSwitchTransactions.held.insert(source.id)
        CockpitRuntimeSwitchTransactions.liveRequests[source.id] = intent.requestID
        defer { CockpitRuntimeSwitchTransactions.liveRequests[source.id] = nil }
        try await CockpitRuntimeSwitchTransactions.$executing.withValue(source.id) {
            do {
                try await finishRuntimeSwitch(intent, adapter: adapter)
                CockpitRuntimeSwitchTransactions.held.remove(source.id)
            } catch {
                let pending = try await RuntimeSwitchTransactionStore.shared.pending()
                if !pending.contains(where: { $0.intent.source.id == source.id }) {
                    CockpitRuntimeSwitchTransactions.held.remove(source.id)
                }
                throw error
            }
        }
    }

    /// The handover reads a Claude source's transcript under the tile's folder. A tile moved out of a
    /// removed worktree before TC#99 left it under that folder, which its journal segments still name.
    func requireRuntimeSwitchClaudeTranscript(_ source: WorkspaceSession) async throws {
        guard source.isClaudeSession, let thread = source.threadID,
              await carryClaudeTranscript(source, from: []) == .gone else { return }
        let journal = try await RuntimeSessionJournalStore.shared.snapshot(for: source.id)
        let former = Self.formerWorkingDirectories(thread: thread, current: source.path, in: journal.segments)
        guard await carryClaudeTranscript(source, from: former) == .gone else { return }
        throw RuntimeSwitchSourceError.missingClaudeTranscript(conversation: thread, directory: source.path)
    }

    /// The other folders this conversation ran in, newest first and each once.
    nonisolated static func formerWorkingDirectories(
        thread: String, current: String, in segments: [RuntimeSessionSegment],
    ) -> [String] {
        segments.reversed()
            .filter { $0.threadID == thread && $0.workingDirectory != current }
            .map(\.workingDirectory)
            .reduce(into: [String]()) { folders, folder in
                if !folders.contains(folder) {
                    folders.append(folder)
                }
            }
    }

    private func finishRuntimeSwitch(
        _ intent: RuntimeSwitchIntent, adapter: CockpitRuntimeSwitchAdapter,
    ) async throws {
        let coordinator = CockpitRuntimeSwitchTransactions.coordinator
        // The acceptance window opens once the target holds its package; a confirmation dialog in
        // prepare can wait for the user as long as needed without consuming it. Until 16.11.2026 it
        // opened at the launch, and a loaded target (086) got its package after two of three minutes.
        var deadline: ContinuousClock.Instant?, awaiting: ContinuousClock.Instant?
        repeat {
            let result = try await coordinator.execute(intent, adapter: adapter)
            if result.phase == .committed {
                return
            }
            if result.phase == .rolledBack {
                throw NativeControlError(result.failure ?? "Der Laufzeitwechsel wurde zurückgenommen.")
            }
            guard result.phase == .awaitingAcceptance else {
                throw NativeControlError(result.failure ?? "Writerzustand ungeklärt; Wechsel bleibt angehalten.")
            }
            // A refused package is never typed; waiting for its confirmation would only delay the rollback.
            if let refusal = runtimeSwitchPackageRefusal(intent) {
                _ = try await coordinator.rollBackInterrupted(intent, adapter: adapter)
                throw NativeControlError(Self.packageRefusedFailure(refusal))
            }
            let since = awaiting ?? .now
            awaiting = since
            guard let due = deadline ?? Self.acceptanceDeadline(
                packageDelivered: runtimeSwitchPackageDelivered(intent), awaitingSince: since, now: .now,
            ) else {
                try await Task.sleep(for: .seconds(2))
                continue
            }
            deadline = due
            if ContinuousClock.now >= due {
                let delivered = runtimeSwitchPackageDelivered(intent)
                _ = try await coordinator.rollBackInterrupted(intent, adapter: adapter)
                throw NativeControlError(Self.acceptanceFailure(packageDelivered: delivered))
            }
            try await Task.sleep(for: .seconds(2))
        } while true
    }

    /// The window for the target's own confirmation once it holds the package; nil while the package
    /// still waits for its turn, at most `packageLimit` after the switch began to await acceptance.
    nonisolated static func acceptanceDeadline(
        packageDelivered: Bool, awaitingSince: ContinuousClock.Instant, now: ContinuousClock.Instant,
    ) -> ContinuousClock.Instant? {
        if packageDelivered {
            return now.advanced(by: acceptanceWindow)
        }
        let cap = awaitingSince.advanced(by: packageLimit)
        return now >= cap ? cap : nil
    }

    nonisolated static let acceptanceWindow: Duration = .seconds(300)
    nonisolated static let packageLimit: Duration = .seconds(600)
}

/// Why a tile cannot be switched before anything is quiesced, with what the user can do about it.
enum RuntimeSwitchSourceError: LocalizedError, Equatable {
    case missingThread
    case missingClaudeTranscript(conversation: String, directory: String)

    var errorDescription: String? {
        switch self {
        case .missingThread:
            String(localized: """
            Die Kachel hat noch keine native Sitzung (Sessionreferenz fehlt), die wechseln könnte. \
            Öffne die Kachel einmal; ihr Start legt die Sitzung an, danach ist der Wechsel möglich.
            """, bundle: .main)
        case let .missingClaudeTranscript(conversation, directory):
            String(localized: """
            Der Claude-Verlauf \(conversation) liegt weder in \(directory) noch in einem früheren \
            Arbeitsordner dieser Kachel; ohne ihn gibt es keine Übergabe. Setze die Arbeit in einer \
            neuen Session fort.
            """, bundle: .main)
        }
    }
}

/// The provider contract is implemented through existing native ports composed by AppShell.
@MainActor
final class CockpitRuntimeSwitchAdapter: RuntimeSwitchAdapting {
    let root: CockpitRootView
    let source: WorkspaceSession
    let check: @MainActor @Sendable () throws -> Void
    let transition: CockpitAccountSwitchTransition?
    let modelAuthorization: CockpitModelSwitchAuthorization?
    var goalTransferAttempted = false
    /// One look whether the package lies on the target's host, one redelivery if not (TC#167).
    let hostPackage = RuntimeHandoffHostRedelivery()
    var nativeModelConfirmed = false
    /// The API account whose new conversation the user confirmed in prepare.
    var confirmedAPIStart: AccountID?
    /// Quiesce cut a running source turn off; a live rollback lets the restarted source go on with it.
    var sourceTurnCutOff = false
    /// A credit refusal from this switch's own attempt ends it by name (`requireRuntimeSwitchTargetCredit`).
    let begun = Date()

    init(
        root: CockpitRootView, source: WorkspaceSession, transition: CockpitAccountSwitchTransition? = nil,
        modelAuthorization: CockpitModelSwitchAuthorization? = nil,
        check: @escaping @MainActor @Sendable () throws -> Void,
    ) {
        self.root = root
        self.source = source
        self.check = check
        self.transition = transition
        self.modelAuthorization = modelAuthorization
    }

    var capabilities: RuntimeSwitchAdapterCapabilities {
        .init(resume: true, setModel: true, exportTranscript: true, startWithHandoff: true, goal: true)
    }

    func authorize(_ transaction: RuntimeSwitchTransaction) throws {
        try root.requireRuntimeSwitchTargetCredit(transaction.intent, since: begun)
        try check()
        try modelAuthorization?.requireCurrent()
        try root.requireRuntimeSwitchBinding(transaction, source: source)
    }

    func prepare(_ transaction: RuntimeSwitchTransaction) async throws -> RuntimeSwitchPreparation {
        try transition?.requireSource(source, targetAccountID: transaction.intent.target.accountID)
        try await modelAuthorization?.authorize()
        try await root.validateRuntimeSwitchTarget(transaction, authorize: { try self.authorize(transaction) })
        try await root.admitRuntimeSwitchAPIStart(transaction, adapter: self)
        // The saving mode's effect check reaches the switch's target: model, account and project, not
        // only the delegation path (ADR 0057 point 4).
        try await root.requireStartSpendingAllowed(
            projectID: source.projectID, provider: root.spendingProvider(of: transaction.intent.target)?.rawValue,
            model: transaction.intent.target.model, effort: transaction.intent.target.reasoningEffort,
            account: transaction.intent.target.accountID,
            delegation: "switch:\(transaction.intent.source.id.rawValue.uuidString)",
        )
        try authorize(transaction)
        // After every refusal above, so a reserve or stop keeps its own reason (TC#99).
        try await root.requireRuntimeSwitchClaudeTranscript(source)
        try authorize(transaction)
        let goal = try await root.runtimeHandoffGoal(source)
        try authorize(transaction)
        let handoff = try await root.writeRuntimeHandoffPackage(source, transaction: transaction, goal: goal)
        return .init(goal: goal, handoff: handoff)
    }

    func quiesce(_ transaction: RuntimeSwitchTransaction) async throws -> RuntimeHandoffFile {
        try await root.quiesceRuntimeSwitch(transaction, adapter: self)
    }

    /// The tile that delivers (lease holder or creator of the running build) is refused before anything
    /// is quiesced; any other tile of that project switches (its delivery runs elsewhere).
    func deliveryInProgress(_ transaction: RuntimeSwitchTransaction) async throws -> String? {
        root.runningDeliveryReason(
            of: source.id, sessionPath: transaction.intent.source.workingDirectory ?? source.path,
        )
    }

    func start(
        _ transaction: RuntimeSwitchTransaction,
        checkpoint: @escaping @MainActor (PersistedSessionReference) async throws -> Void,
    ) async throws {
        do {
            try await root.startRuntimeSwitch(transaction, adapter: self, checkpoint: checkpoint)
        } catch is CancellationError where !Task.isCancelled {
            throw NativeControlError("Zielstart abgebrochen; die Quelle wird wiederhergestellt.")
        }
    }

    func confirmAcceptance(_ transaction: RuntimeSwitchTransaction) async throws -> Bool {
        try await root.confirmRuntimeSwitchAcceptance(transaction, adapter: self)
    }

    func commit(_ transaction: RuntimeSwitchTransaction) async throws {
        try authorize(transaction)
        guard let current = root.workspaceSessions.first(where: { $0.id == source.id }) else {
            throw RuntimeJournalError.bindingChanged
        }
        CockpitOpenCodeTurnLimit.endEpisode(source)
        await root.rebindHandedOffProjectLead(current)
    }

    func rollback(_ transaction: RuntimeSwitchTransaction) async throws {
        try await root.rollBackRuntimeSwitch(transaction, adapter: self)
    }

    func recover(_: RuntimeSwitchTransaction) async throws -> RuntimeSwitchRecovery {
        // An uncertain launch is never replayed. A fresh start requires another explicit intent.
        .rollback
    }

    func usesNativeModelMutation(_ transaction: RuntimeSwitchTransaction) -> Bool {
        !source.isClaudeSession && !source.isOpenCodeSession && !source.isAntigravitySession
            && transaction.intent.sourceTarget.provider == transaction.intent.target.provider
            && source.accountID == transaction.intent.target.accountID
    }
}
