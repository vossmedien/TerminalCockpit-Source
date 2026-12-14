import CoreDomain
import Foundation
import Observation
import PersistenceAPI
import SessionFeature
import TerminalAPI

enum WorkspaceRestorePolicy: Equatable {
    case awaitingDecision
    case automatic
    case rememberedOnly
    case safe

    var recoversRememberedSessions: Bool {
        self == .automatic || self == .rememberedOnly
    }
}

enum WorkspaceRestoreOutcome {
    case restored(WorkspaceSession)
    case skipped
    case failed(WorkspaceRestorationFailure)
}

/// The launch paths a restore may take before it falls back to resuming the saved thread: a managed
/// remote backend, an already-running retained process, or a fresh native session for a tile that was
/// saved without a thread (a provider change on a closed tile).
struct WorkspaceRestorePreparations {
    var managed: (@MainActor (WorkspaceSession) async throws -> CodexSessionLaunch?)?
    var retained: (@MainActor (WorkspaceSession, URL) async throws -> TerminalLaunchConfiguration?)?
    var fresh: (@MainActor (WorkspaceSession, URL) async throws -> CodexSessionLaunch?)?
}

@MainActor
@Observable
final class WorkspaceRestoreCoordinator {
    private let gate: LazyResumeGate
    private var tasks: [SessionID: Task<WorkspaceRestoreOutcome, Never>] = [:]
    private var completed = Set<SessionID>()

    init(gate: LazyResumeGate = LazyResumeGate()) {
        self.gate = gate
    }

    func restore(
        _ session: WorkspaceSession,
        runtime: WorkspaceSessionRuntime?,
        commands: SessionCommandCoordinator?,
        permissions: SessionPermissionConfiguration? = nil,
        force: Bool = false,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)? = nil,
        replacementReceipt: WorkspaceSessionReplacementReceipt? = nil,
        authorizeLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
        preparations: WorkspaceRestorePreparations = .init(),
    ) async -> WorkspaceRestoreOutcome {
        guard case .pending = session.restoration,
              let runtime,
              let commands
        else { return .skipped }
        if completed.contains(session.id), !force {
            return .skipped
        }
        if let task = tasks[session.id] {
            return await task.value
        }

        let task = Task<WorkspaceRestoreOutcome, Never> { @MainActor [gate] in
            do {
                try await gate.waitForTurn()
                return try await restorePending(
                    session, runtime: runtime, commands: commands, permissions: permissions,
                    stillWanted: stillWanted, replacement: (replacementReceipt, authorizeLaunch),
                    preparations: preparations,
                )
            } catch is CancellationError {
                return .skipped
            } catch {
                return WorkspaceRestoreOutcome.failed(restorationFailure(for: error))
            }
        }
        tasks[session.id] = task
        let outcome = await task.value
        finishRestore(session.id, outcome: outcome)
        return outcome
    }
}

private extension WorkspaceRestoreCoordinator {
    func restorePending(
        _ session: WorkspaceSession,
        runtime: WorkspaceSessionRuntime,
        commands: SessionCommandCoordinator,
        permissions: SessionPermissionConfiguration?,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)?,
        replacement: (
            receipt: WorkspaceSessionReplacementReceipt?,
            authorize: (@MainActor @Sendable () async throws -> Void)?,
        ),
        preparations: WorkspaceRestorePreparations,
    ) async throws -> WorkspaceRestoreOutcome {
        guard stillWanted?(session) ?? true else { throw CancellationError() }
        let directory = try await validatedWorkingDirectory(session.path)
        guard stillWanted?(session) ?? true else { throw CancellationError() }
        if let configuration = try await preparations.retained?(session, directory) {
            guard stillWanted?(session) ?? true else { throw CancellationError() }
            let restored = session.reattachedRetainedTerminal()
            try await runtime.replaceDescriptor(
                restored, configuration: configuration, stillWanted: stillWanted,
                replacementReceipt: replacement.receipt, authorizeLaunch: replacement.authorize,
            )
            return .restored(restored)
        }
        // A tile saved without a native thread (a provider change on a closed tile) opens a fresh
        // session; everything else continues the thread it saved.
        let fresh = try await preparations.fresh?(session, directory)
        guard stillWanted?(session) ?? true else { throw CancellationError() }
        let managed = fresh == nil ? try await preparations.managed?(session) : nil
        guard stillWanted?(session) ?? true else { throw CancellationError() }
        let launch = if let fresh {
            fresh
        } else if let managed {
            managed
        } else {
            try await commands.restore(
                persistedReference(session), workingDirectory: directory, permissions: permissions,
            )
        }
        guard stillWanted?(session) ?? true else { throw CancellationError() }
        let restored = session.replacing(with: launch)
        try await runtime.replaceDescriptor(
            restored, configuration: launch.plan.configuration, stillWanted: stillWanted,
            replacementReceipt: replacement.receipt, authorizeLaunch: replacement.authorize,
        )
        return .restored(restored)
    }

    func finishRestore(_ id: SessionID, outcome: WorkspaceRestoreOutcome) {
        tasks[id] = nil
        if case .restored = outcome {
            completed.insert(id)
        }
    }

    func persistedReference(_ session: WorkspaceSession) throws -> PersistedSessionReference {
        guard let reference = session.persistedReference else {
            throw WorkspaceRestoreError.missingThreadID
        }
        return reference
    }

    func validatedWorkingDirectory(_ path: String) async throws -> URL {
        let directory = URL(
            fileURLWithPath: (path as NSString).expandingTildeInPath,
            isDirectory: true,
        )
        let isReachable = await Task.detached(priority: .utility) {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }.value
        guard isReachable else { throw WorkspaceRestoreError.workingDirectoryUnavailable }
        return directory
    }

    func restorationFailure(for error: Error) -> WorkspaceRestorationFailure {
        if let error = error as? WorkspaceRestoreError {
            return error.restorationFailure
        }
        if let commandError = error as? SessionCommandError,
           case .accountUnavailable = commandError {
            return WorkspaceRestorationFailure(
                message: error.localizedDescription,
                recovery: .authenticate,
            )
        }
        return WorkspaceRestorationFailure(
            message: error.localizedDescription,
            recovery: .none,
        )
    }
}

private enum WorkspaceRestoreError: LocalizedError {
    case missingThreadID
    case workingDirectoryUnavailable

    var errorDescription: String? {
        switch self {
        case .missingThreadID:
            String(localized: "Die gespeicherte Thread-ID fehlt.", bundle: .main)
        case .workingDirectoryUnavailable:
            String(localized: "Das gespeicherte Startverzeichnis ist nicht erreichbar.", bundle: .main)
        }
    }

    var restorationFailure: WorkspaceRestorationFailure {
        let recovery: WorkspaceRestorationFailure.Recovery = switch self {
        case .missingThreadID:
            .none
        case .workingDirectoryUnavailable:
            .repairWorkingDirectory
        }
        return WorkspaceRestorationFailure(
            message: errorDescription ?? String(localized: "Unbekannter Wiederherstellungsfehler.", bundle: .main),
            recovery: recovery,
        )
    }
}
