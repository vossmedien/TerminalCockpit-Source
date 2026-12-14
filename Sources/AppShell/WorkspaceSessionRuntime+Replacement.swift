import CoreDomain
import Foundation
import ProjectFeature
import SessionFeature
import TerminalAPI
import TerminalHostProtocol
import TerminalSwiftTermAdapter

@MainActor
final class WorkspaceSessionReplacementReceipt {
    private var ownedStop: (pid: Int32, birth: Date)?
    private var ownedLaunch: (pid: Int32, birth: Date)?
    private var ownedLaunchDescriptor: WorkspaceSession?

    func recordOwnedStop(pid: Int32, birth: Date) {
        ownedStop = (pid, birth)
    }

    func confirmsOwnedStop(pid: Int32?, birth: Date?) -> Bool {
        guard let ownedStop else { return false }
        return ownedStop.pid == pid && ownedStop.birth == birth
    }

    func recordOwnedLaunch(pid: Int32, birth: Date, descriptor: WorkspaceSession? = nil) {
        ownedLaunch = (pid, birth)
        ownedLaunchDescriptor = descriptor
    }

    func confirmsOwnedLaunch(pid: Int32?, birth: Date?) -> Bool {
        guard let ownedLaunch else { return false }
        return ownedLaunch.pid == pid && ownedLaunch.birth == birth
    }

    func confirmsOwnedInstructions(_ session: WorkspaceSession) -> Bool {
        // Restore refreshes the snapshot timestamp. Accept only the snapshot our own launch installed.
        guard let ownedLaunchDescriptor else { return false }
        return ownedLaunchDescriptor.id == session.id
            && ownedLaunchDescriptor.instructions == session.instructions
    }
}

extension WorkspaceSessionRuntime {
    /// Each requeue waits for the host's own reservation; past this many the start ends definitely
    /// unstarted instead of cycling while resources keep flapping between reservation and begin.
    static let maximumHostRequeues = 8

    /// Runs one admitted start attempt; when the host answers it with its queued ticket, `requeue`
    /// waits for that ticket's reservation and the same original begins again. Returns after the one
    /// attempt that was not queued; the last queued answer is rethrown.
    static func beginAdmittedStart(
        _ attempt: @MainActor () async throws -> Void, requeue: (HostStartTicket) async throws -> Void,
    ) async throws {
        for round in 0 ... maximumHostRequeues {
            do {
                return try await attempt()
            } catch let HostClientError.startWaiting(ticket) where round < maximumHostRequeues {
                try await requeue(ticket)
            }
        }
    }

    func replaceDescriptor(
        _ descriptor: WorkspaceSession, configuration: TerminalLaunchConfiguration,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)? = nil,
        replacementReceipt: WorkspaceSessionReplacementReceipt? = nil,
        authorizeLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
    ) async throws {
        guard !replacementInProgress else { throw CockpitResourceControlError.startInFlight }
        replacementInProgress = true
        defer { replacementInProgress = false; resourceTerminal?.clearResourceStartAuthorization() }
        try CockpitResourceComposition.shared.requireMaterialization(descriptor.id)
        guard stillWanted?(descriptor) ?? true else { throw CancellationError() }
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try CockpitScopeStopLatch.shared.requireAllowed(session: descriptor.id, project: descriptor.projectID)
        let hosted = configuration.persisting(CockpitPersistentTerminals.persistence(
            for: descriptor, configuration: configuration,
        ))
        let preparedConfiguration = try await PreparedTerminalLaunchConfiguration.prepare(hosted)
        try await requireReplacementAllowed(descriptor, permit, stillWanted, authorizeLaunch)
        let composition = CockpitResourceComposition.shared
        var resourceStart = try await prepareResourceReplacement(
            descriptor, configuration: hosted, permit: permit, stillWanted: stillWanted, authorize: authorizeLaunch,
        )
        var attempted = false
        do {
            try await requireReplacementAllowed(descriptor, permit, stillWanted, authorizeLaunch)
            try await stopReplacedRuntime(replacementReceipt)
            try await requireReplacementAllowed(descriptor, permit, stillWanted, authorizeLaunch)
            applyReplacementDescriptor(descriptor)
            try await beginReplacement(
                descriptor, hosted: hosted, prepared: preparedConfiguration,
                resourceStart: &resourceStart, attempted: &attempted,
            ) { try await self.requireReplacementAllowed(descriptor, permit, stillWanted, authorizeLaunch) }
            try await finishReplacement(descriptor, permit, hosted: hosted, receipt: replacementReceipt)
        } catch {
            if let resourceStart {
                await composition.settleTerminalStart(resourceStart, attempted: attempted)
            }
            throw error
        }
        if let resourceStart {
            await composition.settleTerminalStart(resourceStart, attempted: attempted)
        }
    }

    /// The one admitted begin of this replacement. A host-queued answer spawned nothing: it waits for the
    /// same ticket's reservation and begins again; the last queued answer ends the start unstarted.
    private func beginReplacement(
        _ descriptor: WorkspaceSession, hosted: TerminalLaunchConfiguration,
        prepared: PreparedTerminalLaunchConfiguration,
        resourceStart: inout CockpitPreparedResourceStart?, attempted: inout Bool,
        requireAllowed: @MainActor () async throws -> Void,
    ) async throws {
        let composition = CockpitResourceComposition.shared
        let reachedStartBefore = CockpitWorkerStartAttempts.reachedStart(descriptor.id)
        try await Self.endingUnstarted(descriptor.id, reachedStartBefore: reachedStartBefore) {
            attempted = false
        } begin: {
            try await Self.beginAdmittedStart {
                if let resourceStart, let resourceTerminal {
                    try composition.authorizeTerminalStart(resourceStart, terminal: resourceTerminal)
                }
                CockpitWorkerStartAttempts.mayStart(descriptor.id)
                attempted = true
                withdrawProgramStatus()
                try lifecycle.start(preparedConfiguration: prepared)
                lastResourceConfiguration = hosted
                // A remote tile's attach answers later; its failure is this attempt's failure.
                try await resourceTerminal?.finishStart()
            } requeue: { ticket in
                attempted = false
                if !reachedStartBefore {
                    CockpitWorkerStartAttempts.returnBeforeStart(descriptor.id)
                }
                guard let queued = resourceStart else { throw HostClientError.startWaiting(ticket) }
                resourceStart = try await composition.requeueTerminalStart(queued, queued: ticket) {
                    try await requireAllowed()
                    try CockpitAccountWorkReserve.shared.requireWork(descriptor.accountID)
                }
                try await requireAllowed()
            }
        }
    }

    /// A begin the host answered without a process, still queued after the bounded requeues or with its
    /// reservation ended first (TC#97), ends the start provably unstarted: declined and resendable, never
    /// unknown. Any other failure keeps the start as attempted.
    static func endingUnstarted(
        _ id: SessionID, reachedStartBefore: Bool, unstarted: () -> Void,
        begin: @MainActor () async throws -> Void,
    ) async throws {
        do {
            try await begin()
        } catch let error as HostClientError where error.spawnedNothing {
            unstarted()
            if !reachedStartBefore {
                CockpitWorkerStartAttempts.returnBeforeStart(id)
            }
            throw error
        }
    }

    private func prepareResourceReplacement(
        _ descriptor: WorkspaceSession, configuration: TerminalLaunchConfiguration, permit: CockpitGlobalStopPermit,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)?,
        authorize: (@MainActor @Sendable () async throws -> Void)?,
    ) async throws -> CockpitPreparedResourceStart? {
        if let resourceTerminal {
            try await CockpitResourceComposition.shared.prepareTerminalStart(
                resourceTerminal, session: descriptor, configuration: configuration,
            ) {
                try await self.requireReplacementAllowed(descriptor, permit, stillWanted, authorize)
            }
        } else {
            nil
        }
    }

    private func stopReplacedRuntime(_ receipt: WorkspaceSessionReplacementReceipt?) async throws {
        guard lifecycle.isRunning else { return }
        let pid = lifecycle.processIdentifier
        let birth = pid.flatMap { ProcessAncestry.startDate(of: $0) }
        try await lifecycle.stop()
        if let pid, let birth {
            receipt?.recordOwnedStop(pid: pid, birth: birth)
        }
    }

    /// No suspension since the start of a local tile: its process and its receipt appear together.
    private func finishReplacement(
        _ descriptor: WorkspaceSession, _ permit: CockpitGlobalStopPermit, hosted: TerminalLaunchConfiguration,
        receipt: WorkspaceSessionReplacementReceipt?,
    ) async throws {
        if hosted.persistence?.remote != nil {
            try await Self.requireStartStillAllowed(lifecycle) {
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                try CockpitScopeStopLatch.shared.requireAllowed(session: descriptor.id, project: descriptor.projectID)
            }
        }
        if let pid = lifecycle.processIdentifier, let birth = ProcessAncestry.startDate(of: pid) {
            receipt?.recordOwnedLaunch(pid: pid, birth: birth, descriptor: descriptor)
        }
        requiresFreshLaunch = false
        lifecycle.setSurfaceActive(attachedOwnerID != nil)
    }

    /// Stops and cancellations that arrived while a remote tile attached (ADR 0063). A stop ends the
    /// process here in case its own pass missed this tile. A mere cancellation ends only a process this
    /// start created; one that ran before stays attached and visible, its start unconfirmed.
    /// `stillWanted` is not asked again: before the receipt it cannot know this process as its own.
    static func requireStartStillAllowed(
        _ lifecycle: TerminalLifecycleController, stops: @MainActor () throws -> Void,
    ) async throws {
        do {
            try stops()
        } catch {
            try await endStarted(lifecycle)
            throw error
        }
        if Task.isCancelled {
            if !lifecycle.didReattach {
                try await endStarted(lifecycle)
            }
            throw CancellationError()
        }
        guard case .running = lifecycle.state else { throw TerminalError.notRunning }
    }

    /// Outside the caller's task: in a cancelled one the stop's waits would return at once and spin.
    private static func endStarted(_ lifecycle: TerminalLifecycleController) async throws {
        try await Task { @MainActor in try await lifecycle.stop() }.value
    }

    private func requireReplacementAllowed(
        _ descriptor: WorkspaceSession, _ permit: CockpitGlobalStopPermit,
        _ stillWanted: (@MainActor (WorkspaceSession) -> Bool)?,
        _ authorize: (@MainActor @Sendable () async throws -> Void)?,
    ) async throws {
        try await authorize?()
        try CockpitResourceComposition.shared.requireMaterialization(descriptor.id)
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        guard !Task.isCancelled, stillWanted?(descriptor) ?? true else { throw CancellationError() }
        try CockpitScopeStopLatch.shared.requireAllowed(session: descriptor.id, project: descriptor.projectID)
        try CockpitWorktreeRemovalFence.requireAllowed(descriptor.path)
    }
}

extension WorkspaceSessionRuntimeStore {
    /// A configuration-only switch must not replay its old launch or start when a tile becomes visible.
    func invalidateStoppedLaunch(_ sessionID: SessionID) {
        if let runtime = runtime(for: sessionID) {
            runtime.requiresFreshLaunch = true
        } else {
            deferredFreshLaunches.insert(sessionID)
        }
    }

    func requiresFreshLaunch(for sessionID: SessionID) -> Bool {
        deferredFreshLaunches.contains(sessionID) || runtime(for: sessionID)?.requiresFreshLaunch == true
    }
}
