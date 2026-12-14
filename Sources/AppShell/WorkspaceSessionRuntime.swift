import CoreDomain
import Foundation
import Observation
import SessionFeature
import TerminalAPI
import TerminalSwiftTermAdapter

@MainActor
@Observable
final class WorkspaceSessionRuntime {
    let lifecycle: TerminalLifecycleController
    let keyboardDiagnostics: TerminalKeyboardDiagnosticController?
    let resourceTerminal: (any TerminalResourceStartControlling)?
    private var descriptor: WorkspaceSession
    var requiresFreshLaunch = false
    @ObservationIgnored var replacementInProgress = false
    @ObservationIgnored var lastResourceConfiguration: TerminalLaunchConfiguration?
    /// Where this tile's terminal reports its program status (TC#80 E4b); tests bind their own.
    @ObservationIgnored var signalBoard = AgentSignalBoard.shared
    var sessionID: SessionID {
        descriptor.id
    }

    var accountID: AccountID {
        descriptor.accountID
    }

    private let registry: TerminalSurfaceRegistry
    private(set) var attachedOwnerID: UUID?
    @ObservationIgnored private(set) lazy var attention = TerminalAttentionSampler(lifecycle: lifecycle)

    init(
        descriptor: WorkspaceSession,
        terminal: any TerminalSession,
        registry: TerminalSurfaceRegistry,
    ) {
        self.descriptor = descriptor
        self.registry = registry
        keyboardDiagnostics = TerminalKeyboardDiagnosticController(
            sessionID: descriptor.id.rawValue,
            terminal: terminal,
        )
        lifecycle = TerminalLifecycleController(session: terminal)
        resourceTerminal = terminal as? any TerminalResourceStartControlling
        resourceTerminal?.requireResourceStartControl()
        lifecycle.setSurfaceActive(false)
        installTerminalHooks()
        bindProgramStatus(terminal)
    }

    var activity: WorkspaceSession.Activity {
        switch lifecycle.state {
        case .idle: descriptor.activity
        case .starting: .starting
        case .running: .running
        case .stopping: .stopping
        case .exited: .exited
        case .failed: .failed
        }
    }

    var threadID: String? {
        descriptor.threadID
    }

    var threadKey: CodexThreadKey? {
        descriptor.threadKey
    }

    var requiresRestore: Bool {
        // A failed restore is not a launch plan; never substitute a login shell.
        requiresFreshLaunch || descriptor.restoration != .none || (resourceTerminal != nil && !lifecycle.isRunning)
    }

    @discardableResult
    func attach(ownerID: UUID) -> Bool {
        guard CockpitResourceComposition.shared.permitsMaterialization(descriptor.id),
              !CockpitGlobalStopPolicy.shared.isStopped, !requiresRestore,
              // Opening a tile of a stopped session or project must not start it again.
              !CockpitScopeStopLatch.shared.blocks(session: descriptor.id, project: descriptor.projectID),
              // A worker worktree whose removal runs right now takes no reopened tile.
              !CockpitWorktreeRemovalFence.blocks(descriptor.path)
        else { return false }
        guard registry.acquire(sessionID: descriptor.id, ownerID: ownerID) else { return false }
        do {
            if !lifecycle.isRunning {
                withdrawProgramStatus()
                if lifecycle.canRestart {
                    // A failed replay (e.g. an ended retained frontend) waits for an explicit, guarded
                    // restore instead of staying on "Terminal wird verbunden" for good.
                    do { try lifecycle.restartStopped() } catch { requiresFreshLaunch = true; throw error }
                } else {
                    try lifecycle.start(configuration: shellConfiguration())
                }
            }
            lifecycle.setSurfaceActive(true)
            attachedOwnerID = ownerID
            return true
        } catch {
            registry.release(sessionID: descriptor.id, ownerID: ownerID)
            return false
        }
    }

    func detach(ownerID: UUID) {
        guard attachedOwnerID == ownerID else { return }
        lifecycle.setSurfaceActive(false)
        attachedOwnerID = nil
        registry.release(sessionID: descriptor.id, ownerID: ownerID)
    }

    @discardableResult
    func transferAttachment(to ownerID: UUID) -> Bool {
        guard !requiresFreshLaunch else { return false }
        guard attachedOwnerID != ownerID else { return true }
        // A view that vanished without detaching can keep its lease; the visible view claiming
        // the surface takes it over instead of staying on "Terminal wird verbunden" for good.
        let previousOwner = attachedOwnerID ?? registry.owner(of: descriptor.id)
        if let previousOwner {
            registry.release(sessionID: descriptor.id, ownerID: previousOwner)
            attachedOwnerID = nil
        }
        guard attach(ownerID: ownerID) else {
            if let previousOwner {
                _ = attach(ownerID: previousOwner)
            }
            return false
        }
        return true
    }

    func updateDescriptor(_ descriptor: WorkspaceSession) {
        guard descriptor.id == self.descriptor.id else { return }
        applyReplacementDescriptor(descriptor)
    }

    /// Explicit process replacement may install a new binding; passive refresh may not.
    func applyReplacementDescriptor(_ descriptor: WorkspaceSession) {
        clearFeedbackForChangedBinding(descriptor)
        self.descriptor = descriptor
    }

    private func clearFeedbackForChangedBinding(_ next: WorkspaceSession) {
        guard next.accountID != descriptor.accountID || next.threadID != descriptor.threadID else { return }
        CockpitAccountWorkReserve.shared.inputFeedback[descriptor.id] = nil
        withdrawProgramStatus()
    }

    private func shellConfiguration() -> TerminalLaunchConfiguration {
        let expandedPath = (descriptor.path as NSString).expandingTildeInPath
        return TerminalLaunchConfiguration(
            executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-l"],
            workingDirectory: URL(fileURLWithPath: expandedPath, isDirectory: true),
            scrollbackLines: 2000,
        )
    }
}

@MainActor
@Observable
final class WorkspaceSessionRuntimeStore {
    private var runtimes: [SessionID: WorkspaceSessionRuntime]
    private var deferredRestoredSessions: [SessionID: WorkspaceSession] = [:]
    var deferredFreshLaunches = Set<SessionID>()
    private let factory: TerminalSessionFactory?
    private let registry = TerminalSurfaceRegistry()
    private var terminalFontSize: CGFloat = 13

    init(sessions: [WorkspaceSession], factory: TerminalSessionFactory?) {
        self.factory = factory
        let sharedRegistry = registry
        var created: [SessionID: WorkspaceSessionRuntime] = [:]
        var boundThreads = Set<CodexThreadKey>()
        for session in sessions {
            guard CockpitResourceComposition.shared.permitsMaterialization(session.id) else { continue }
            if let threadKey = session.threadKey, !boundThreads.insert(threadKey).inserted {
                continue
            }
            guard let terminal = factory?.makeSession() else { continue }
            created[session.id] = WorkspaceSessionRuntime(
                descriptor: session,
                terminal: terminal,
                registry: sharedRegistry,
            )
        }
        runtimes = created
    }

    func runtime(for sessionID: SessionID) -> WorkspaceSessionRuntime? {
        runtimes[sessionID]
    }

    @discardableResult
    func materialize(_ session: WorkspaceSession) -> WorkspaceSessionRuntime? {
        guard CockpitResourceComposition.shared.permitsMaterialization(session.id) else { return nil }
        if let runtime = runtimes[session.id] {
            runtime.updateDescriptor(session)
            deferredRestoredSessions.removeValue(forKey: session.id)
            return runtime
        }
        guard deferredRestoredSessions[session.id] != nil else { return nil }
        if let threadKey = session.threadKey,
           let boundSessionID = sessionID(boundTo: threadKey),
           boundSessionID != session.id {
            return nil
        }
        guard let terminal = factory?.makeSession() else { return nil }
        let runtime = WorkspaceSessionRuntime(descriptor: session, terminal: terminal, registry: registry)
        runtime.requiresFreshLaunch = deferredFreshLaunches.remove(session.id) != nil
        runtime.lifecycle.setFontSize(terminalFontSize)
        deferredRestoredSessions.removeValue(forKey: session.id)
        runtimes[session.id] = runtime
        return runtime
    }

    var activeRendererCount: Int {
        runtimes.values.count { $0.attachedOwnerID != nil }
    }

    func attach(sessionID: SessionID, ownerID: UUID) -> Bool {
        let target = runtimes[sessionID]
            ?? deferredRestoredSessions[sessionID].flatMap(materialize)
        guard let target else { return false }
        return target.attach(ownerID: ownerID)
    }

    func transferAttachment(sessionID: SessionID, to ownerID: UUID) -> Bool {
        let target = runtimes[sessionID]
            ?? deferredRestoredSessions[sessionID].flatMap(materialize)
        return target?.transferAttachment(to: ownerID) == true
    }

    func detach(sessionID: SessionID, ownerID: UUID) {
        runtimes[sessionID]?.detach(ownerID: ownerID)
    }

    func add(_ session: WorkspaceSession) -> WorkspaceSessionRuntime? {
        guard CockpitResourceComposition.shared.permitsMaterialization(session.id), runtimes[session.id] == nil,
              session.threadKey.flatMap({ sessionID(boundTo: $0) }) == nil,
              let terminal = factory?.makeSession()
        else { return nil }
        let runtime = WorkspaceSessionRuntime(descriptor: session, terminal: terminal, registry: registry)
        runtime.requiresFreshLaunch = deferredFreshLaunches.remove(session.id) != nil
        runtime.lifecycle.setFontSize(terminalFontSize)
        runtimes[session.id] = runtime
        return runtime
    }

    func sessionID(boundTo threadKey: CodexThreadKey) -> SessionID? {
        runtimes.first { _, runtime in runtime.threadKey == threadKey }?.key
            ?? deferredRestoredSessions.first { _, session in session.threadKey == threadKey }?.key
    }

    func remove(_ sessionID: SessionID) {
        runtimes.removeValue(forKey: sessionID)
        deferredRestoredSessions.removeValue(forKey: sessionID)
        deferredFreshLaunches.remove(sessionID)
    }

    func shutdown() async {
        for runtime in runtimes.values {
            await runtime.shutdown()
        }
    }

    func setTerminalFontSize(_ size: CGFloat) {
        terminalFontSize = size
        for runtime in runtimes.values {
            runtime.lifecycle.setFontSize(size)
        }
    }

    func bootstrap(_ sessions: [WorkspaceSession]) {
        guard runtimes.isEmpty, deferredRestoredSessions.isEmpty else { return }
        var boundThreads = Set<CodexThreadKey>()
        for session in sessions {
            if let threadKey = session.threadKey, !boundThreads.insert(threadKey).inserted {
                continue
            }
            deferredRestoredSessions[session.id] = session
        }
    }
}
