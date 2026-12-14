import CoreDomain
import Foundation
import ProjectFeature
import TerminalAPI

/// One original scheduled control; only this operation's stop/launch receipts may change its frontend.
@MainActor
final class CockpitModelSwitchAuthorization {
    private let runtime: WorkspaceSessionRuntime
    private let renew: @MainActor @Sendable () async throws -> Void
    private let binding: @MainActor @Sendable (CockpitModelSwitchAuthorization) -> Bool
    private var process: TerminalProcessIdentity?
    private var birth: Date?
    private var replacementReceipt: WorkspaceSessionReplacementReceipt?
    private var wasRunning = true
    private(set) var workspace: RuntimeSwitchSourceBinding

    var effect: @Sendable () async throws -> Void {
        { try await self.authorize() }
    }

    var launchEffect: @MainActor @Sendable () async throws -> Void {
        { try await self.authorize() }
    }

    var stillWanted: @MainActor (WorkspaceSession) -> Bool {
        { _ in (try? self.requireCurrent()) != nil }
    }

    init(
        session: WorkspaceSession, runtime: WorkspaceSessionRuntime, process: TerminalProcessIdentity,
        renew: @escaping @MainActor @Sendable () async throws -> Void,
        binding: @escaping @MainActor @Sendable (CockpitModelSwitchAuthorization) -> Bool,
    ) {
        self.runtime = runtime; self.process = process
        birth = ProcessAncestry.startDate(of: process.processIdentifier)
        workspace = RuntimeSwitchSourceBinding(session)
        self.renew = renew; self.binding = binding
    }

    func authorize() async throws {
        try await renew()
        try requireCurrent()
    }

    func requireCurrent() throws {
        guard !Task.isCancelled, binding(self), frontendIsCurrent() else { throw SessionInputNotWanted() }
    }

    func expectsWorkspace(_ session: WorkspaceSession) throws {
        try requireCurrent()
        workspace = RuntimeSwitchSourceBinding(session)
    }

    func beginReplacement() throws -> WorkspaceSessionReplacementReceipt {
        try requireCurrent()
        wasRunning = runtime.lifecycle.isRunning
        process = runtime.lifecycle.existingProcessIdentity
        birth = process.flatMap { ProcessAncestry.startDate(of: $0.processIdentifier) }
        guard !wasRunning || (process != nil && birth != nil) else { throw SessionInputNotWanted() }
        let receipt = WorkspaceSessionReplacementReceipt()
        replacementReceipt = receipt
        return receipt
    }

    private func frontendIsCurrent() -> Bool {
        let lifecycle = runtime.lifecycle
        if lifecycle.isRunning {
            guard let current = lifecycle.existingProcessIdentity else { return false }
            if current == process {
                return true
            }
            return replacementReceipt?.confirmsOwnedLaunch(
                pid: current.processIdentifier, birth: ProcessAncestry.startDate(of: current.processIdentifier),
            ) == true
        }
        guard lifecycle.processIdentifier == nil, let replacementReceipt else { return false }
        if !wasRunning {
            return process == nil
        }
        return replacementReceipt.confirmsOwnedStop(pid: process?.processIdentifier, birth: birth)
    }
}
