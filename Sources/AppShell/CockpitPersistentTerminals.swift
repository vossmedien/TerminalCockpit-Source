import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import SwiftUI
import TerminalAPI
import TerminalSwiftTermAdapter

/// Persistent terminal host (ADR 0028): remote Codex CLI retention requires its actual session server.
@MainActor
public enum CockpitPersistentTerminals {
    public nonisolated static let enabledKey = "cockpit.terminal.persistent-host"

    public nonisolated static var isEnabled: Bool {
        UserDefaults.cockpit.object(forKey: enabledKey) as? Bool ?? true
    }

    private struct ServerBinding {
        let accountID: AccountID, historyAccountID: AccountID
        let threadID: String, runtimeIdentifier: String
        let persists: Bool
        let confirmedPermissions: SessionPermissionConfiguration?
        let coordinationOnly: Bool
    }

    private static var servers: [SessionID: ServerBinding] = [:]
    private struct RetainedBinding {
        let session: WorkspaceSession
        let process: RetainedTerminalProcess
        let kind: RetainedTerminalProcessInspection.Kind
    }

    private static var retainedBindings: [SessionID: RetainedBinding] = [:]
    private static var bindingRevisions: [SessionID: UInt64] = [:]
    private static var retainedFrontendStop: (@Sendable (String) async throws -> Void)?

    enum SupervisionRoute: Equatable {
        case automatic
        case reattachManagedBackend
        case unavailable
    }

    public static func configureRetainedFrontendStop(_ stop: @escaping @Sendable (String) async throws -> Void) {
        retainedFrontendStop = stop
    }

    static func stopRetainedFrontend(for session: WorkspaceSession) async throws {
        guard let retainedFrontendStop else { throw OrchestrationError.unavailable }
        try await retainedFrontendStop(retainedFrontendKey(for: session))
    }

    /// The PTY-host key of this tile's frontend under its current account.
    static func retainedFrontendKey(for session: WorkspaceSession) -> String {
        session.isClaudeSession ? "session-\(session.id.rawValue.uuidString)"
            : "codex-cli-\(session.accountID.rawValue)-\(session.id.rawValue)"
    }

    static func noteConnection(
        _ connection: OrchestrationTerminalConnection, for session: WorkspaceSession,
        confirmedPermissions: SessionPermissionConfiguration? = nil, coordinationOnly: Bool = false,
    ) {
        guard !session.isClaudeSession, let threadID = session.threadID else { return }
        bindingRevisions[session.id, default: 0] &+= 1
        retainedBindings[session.id] = nil
        let previous = servers[session.id]
        let same = previous?.accountID == session.accountID && previous?.threadID == threadID
            && previous?.historyAccountID == session.effectiveHistoryAccountID
            && previous?.runtimeIdentifier == connection.runtimeIdentifier
        servers[session.id] = ServerBinding(
            accountID: session.accountID, historyAccountID: session.effectiveHistoryAccountID,
            threadID: threadID, runtimeIdentifier: connection.runtimeIdentifier,
            persists: connection.preservesSessionOnDetach,
            confirmedPermissions: confirmedPermissions ?? (same ? previous?.confirmedPermissions : nil),
            coordinationOnly: confirmedPermissions != nil ? coordinationOnly : same && previous?
                .coordinationOnly == true,
        )
    }

    static func confirmsOriginal(_ session: WorkspaceSession, runtimeIdentifier: String? = nil) -> Bool {
        guard let binding = servers[session.id] else { return false }
        return binding.accountID == session.accountID && binding.threadID == session.threadID
            && binding.historyAccountID == session.effectiveHistoryAccountID
            && (runtimeIdentifier == nil || binding.runtimeIdentifier == runtimeIdentifier)
            && binding.confirmedPermissions != nil
    }

    static func hasSessionServer(for session: WorkspaceSession) -> Bool {
        guard let binding = servers[session.id] else { return false }
        return binding.accountID == session.accountID && binding.threadID == session.threadID
    }

    static func beginRetainedInspection(for session: WorkspaceSession) -> UInt64 {
        bindingRevisions[session.id, default: 0] &+= 1
        return bindingRevisions[session.id] ?? 0
    }

    @discardableResult
    static func noteRetainedProcess(
        _ process: RetainedTerminalProcess, kind: RetainedTerminalProcessInspection.Kind,
        for session: WorkspaceSession, inspectionRevision: UInt64? = nil,
    ) -> Bool {
        if let inspectionRevision, bindingRevisions[session.id] != inspectionRevision {
            return false
        }
        retainedBindings[session.id] = RetainedBinding(session: session, process: process, kind: kind)
        return true
    }

    /// A remote frontend proves no backend transport. Cold restoration must not create one
    /// or treat that frontend as a legacy CLI. Mismatched retained evidence also fails closed.
    static func permitsAutomaticSupervision(
        for session: WorkspaceSession, process: TerminalProcessIdentity?,
    ) -> Bool {
        guard let retained = retainedBindings[session.id] else { return true }
        guard retainedBindingMatches(retained, session: session, process: process) else { return false }
        return retained.kind == .legacyLocal
    }

    /// A verified retained managed frontend needs its original backend before any supervision.
    /// Legacy and unknown frontends keep the existing CLI path.
    static func needsManagedBackendReattachment(
        for session: WorkspaceSession, process: TerminalProcessIdentity?,
    ) -> Bool {
        guard let retained = retainedBindings[session.id], retained.kind == .managedRemote else { return false }
        return retainedBindingMatches(retained, session: session, process: process)
    }

    /// A cold restore knows the retained frontend before it can rediscover the session server.
    /// Route that exact binding through the read-only backend lookup instead of treating it as an
    /// ordinary CLI or silently dropping it from supervision.
    static func supervisionRoute(
        for session: WorkspaceSession, process: TerminalProcessIdentity?,
    ) -> SupervisionRoute {
        if needsManagedBackendReattachment(for: session, process: process) {
            return .reattachManagedBackend
        }
        return permitsAutomaticSupervision(for: session, process: process) ? .automatic : .unavailable
    }

    private static func retainedBindingMatches(
        _ retained: RetainedBinding, session: WorkspaceSession, process: TerminalProcessIdentity?,
    ) -> Bool {
        retained.session.projectID == session.projectID
            && RuntimeSwitchSourceBinding(retained.session) == RuntimeSwitchSourceBinding(session)
            && retained.session.computerUsePolicy == session.computerUsePolicy
            && process == retained.process.identity
    }

    /// Identifies an existing host process only after OS evidence binds its PID/birth, CWD and
    /// `--remote resume <thread>` argv to this exact account/session key. It never launches a host.
    static func retainedReattachment(
        for session: WorkspaceSession, workingDirectory: URL,
    ) async throws -> (configuration: TerminalLaunchConfiguration, kind: RetainedTerminalProcessInspection.Kind)? {
        guard !session.isClaudeSession, let threadID = session.threadID else { return nil }
        let revision = beginRetainedInspection(for: session)
        let key = codexKey(for: session)
        let accountID = session.accountID.rawValue.uuidString
        let result: (
            TerminalLaunchConfiguration,
            RetainedTerminalProcess,
            RetainedTerminalProcessInspection.Kind,
        )? = try await Task.detached(priority: .utility) {
            try await inspectedRetainedHostProcess(
                key: key, workingDirectory: workingDirectory, threadID: threadID, accountID: accountID,
            )
        }.value
        // A newer managed connection can arrive while the host read is suspended.
        // Absence after that race is not permission to launch a replacement frontend.
        guard bindingRevisions[session.id] == revision else { throw CancellationError() }
        guard let (configuration, expected, kind) = result else { return nil }
        guard noteRetainedProcess(expected, kind: kind, for: session, inspectionRevision: revision)
        else { throw CancellationError() }
        return (configuration, kind)
    }

    private static func codexKey(for session: WorkspaceSession) -> String {
        "codex-cli-\(session.accountID.rawValue)-\(session.id.rawValue)"
    }

    static func forgetConnection(for session: WorkspaceSession) {
        bindingRevisions[session.id, default: 0] &+= 1
        servers[session.id] = nil
        retainedBindings[session.id] = nil
    }

    static func persistence(
        for session: WorkspaceSession, configuration: TerminalLaunchConfiguration,
    ) -> TerminalPersistence? {
        if let retained = configuration.persistence {
            return retained
        }
        let creationPolicy: TerminalPersistence.CreationPolicy = isEnabled ? .allowNewProcess : .existingProcessOnly
        if session.isClaudeSession {
            return TerminalPersistence(key: "session-\(session.id.rawValue.uuidString)", creationPolicy: creationPolicy)
        }
        guard configuration.executable.lastPathComponent == "codex" else { return nil }
        let remote = configuration.arguments.contains { $0 == "--remote" || $0.hasPrefix("--remote=") }
        if remote {
            guard hasSessionServer(for: session), servers[session.id]?.persists == true else {
                return TerminalPersistence(
                    key: "codex-cli-\(session.accountID.rawValue)-\(session.id.rawValue)",
                    creationPolicy: .existingProcessOnly,
                )
            }
        }
        return TerminalPersistence(
            key: codexKey(for: session), creationPolicy: creationPolicy,
        )
    }
}

private func inspectedRetainedHostProcess(
    key: String, workingDirectory: URL, threadID: String, accountID: String,
) async throws -> (TerminalLaunchConfiguration, RetainedTerminalProcess, RetainedTerminalProcessInspection.Kind)? {
    guard let host = TerminalHostClient.bundled(), let sessions = try host.sessionsIfPresent() else { return nil }
    guard let existing = sessions.first(where: { $0.key == key }) else {
        // An incomplete inventory must not permit a duplicate managed launch.
        guard try host.reopen(key: key) == nil else {
            throw HostClientError.rejected("retained Codex process was omitted from host inventory")
        }
        return nil
    }
    guard existing.processIdentifier > 0,
          let identity = TerminalProcessIdentity.capture(existing.processIdentifier) else {
        throw HostClientError.rejected("retained Codex process identity is unavailable")
    }
    let expected = RetainedTerminalProcess(
        identity: identity, workingDirectory: workingDirectory.standardizedFileURL.path,
        resumedThreadID: threadID, accountID: accountID,
    )
    guard let kind = RetainedTerminalProcessInspection.kind(of: expected) else {
        throw HostClientError.rejected("retained Codex process does not match its saved session")
    }
    try await requireDetachedRetainedHostSession(host, key: key, expected: expected)
    // This executable is never launched: requireExistingProcess makes mismatch fail closed.
    let configuration = TerminalLaunchConfiguration(
        executable: URL(fileURLWithPath: "/usr/bin/true"), workingDirectory: workingDirectory,
    ).persisting(TerminalPersistence(
        key: key, creationPolicy: .requireExistingProcess, retainedProcess: expected,
    ))
    return (configuration, expected, kind)
}

/// The old retained-host keeper opens and immediately closes a one-shot attachment while it
/// preserves pre-1403 processes. It has no authority to replace an actual terminal surface.
/// Re-read the exact PID/birth/key once off the main actor; a stable attachment stays rejected.
private func requireDetachedRetainedHostSession(
    _ host: TerminalHostClient, key: String, expected: RetainedTerminalProcess,
) async throws {
    for attempt in 0 ..< 2 {
        guard let current = try host.sessionsIfPresent()?.first(where: { $0.key == key }) else {
            throw HostClientError.rejected("retained Codex process disappeared")
        }
        guard current.processIdentifier == expected.identity.processIdentifier,
              TerminalProcessIdentity.capture(current.processIdentifier) == expected.identity,
              RetainedTerminalProcessInspection.matches(expected) else {
            throw HostClientError.rejected("retained Codex process identity changed")
        }
        guard current.attached else { return }
        if attempt == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    throw HostClientError.rejected("retained Codex process is already attached")
}

/// Settings switch; it applies from the next start of a tile's process.
struct PersistentTerminalsToggle: View {
    @AppStorage(CockpitPersistentTerminals.enabledKey) private var isOn = true

    var body: some View {
        Toggle(
            String(
                localized: "Codex- und Claude-Kacheln laufen bei Neustart der App weiter (ab dem nächsten Kachelstart)",
                bundle: .main,
            ),
            isOn: $isOn,
        )
    }
}
