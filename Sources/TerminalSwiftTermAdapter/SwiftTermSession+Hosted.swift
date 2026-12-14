import Darwin
import Foundation
import TerminalAPI

/// Launches that outlive the app (ADR 0028): the process runs in the persistent host, and the
/// terminal subscribes to it over the host socket (direct stream, the default since TC#83) or
/// runs the host's attach client. Everything the view does with its local process (input,
/// paste, mouse, size) passes through either unchanged.
///
/// The process is proven here, synchronously: `open`/`reopen` name it and the identity checks
/// below decide before `start` returns. Since TC#84 a direct stream then attaches off the main
/// actor (`TerminalAttachQueue`): replay, connect and attach request run in the background, and
/// the replay reaches only the headless emulator on the parse queue.
extension SwiftTermSession {
    public var persistenceKey: String? {
        isRunning ? hostedSession?.key ?? remoteAttach?.launch.key : nil
    }

    public var didReattach: Bool {
        hostedSession?.reattached ?? remoteAttach?.reattaches ?? false
    }

    /// Only a definitive absence permits a local launch; ambiguous replies never duplicate it.
    func startHosted(_ configuration: TerminalLaunchConfiguration) throws -> Bool {
        guard let persistence = configuration.persistence else { return false }
        if let remote = persistence.remote {
            return try startRemote(configuration, persistence: persistence, remote: remote)
        }
        guard let host else {
            if persistence.creationPolicy == .requireExistingProcess {
                throw HostClientError.unavailable
            }
            return false
        }
        guard let result = try openHostedProcess(host, persistence: persistence, configuration: configuration) else {
            return false
        }
        try requireMatchingRemoteLaunch(result, configuration: configuration)
        if let expected = persistence.retainedProcess,
           result.processIdentifier != expected.identity.processIdentifier
           || !RetainedTerminalProcessInspection.matches(expected) {
            throw HostClientError.rejected("retained process identity changed")
        }
        if persistence.creationPolicy == .requireExistingProcess {
            try requireUnattachedRetainedHostSession(
                host, key: persistence.key, processIdentifier: result.processIdentifier,
                expected: persistence.retainedProcess,
            )
        }
        if result.reattached, result.pendingReplay == nil {
            terminalView.feedRecordedOutput(result.replay)
        }
        attachHosted(host, result: result, key: persistence.key, directory: configuration.workingDirectory)
        guard isRunning else {
            // Never fall back to a second local copy of a process that runs in the host; the
            // next start with this key reattaches to it.
            TerminalHostClient.logger.error("attach client did not start for \(persistence.key, privacy: .public)")
            delegate?.terminalSession(self, didReceive: .terminated(exitCode: nil))
            return true
        }
        hostedSession = (persistence.key, result.processIdentifier, result.reattached, nil)
        let summary = "\(result.reattached ? "reattached" : "started") \(persistence.key) \(result.processIdentifier)"
        TerminalHostClient.logger.notice("\(summary, privacy: .public)")
        delegate?.terminalSession(self, didReceive: .started(processIdentifier: result.processIdentifier))
        return true
    }

    private func requireMatchingRemoteLaunch(
        _ result: TerminalHostClient.OpenResult, configuration: TerminalLaunchConfiguration,
    ) throws {
        guard result.reattached,
              configuration.arguments.contains(where: { $0 == "--remote" || $0.hasPrefix("--remote=") })
        else { return }
        guard let arguments = RetainedTerminalProcessInspection.arguments(of: result.processIdentifier),
              RetainedTerminalProcessInspection.matchesRemoteLaunch(arguments, requested: configuration.arguments),
              RetainedTerminalProcessInspection.workingDirectory(of: result.processIdentifier)
              == configuration.workingDirectory.standardizedFileURL.path else {
            // Keep its process and any draft intact; only an explicit repair may retire it.
            throw HostClientError.rejected("retained Codex frontend targets a different backend or thread")
        }
    }

    /// A one-shot keeper can detach between two host inventory reads. Retry only its short
    /// transition; a stable attachment remains exclusive and is never replaced by this tile.
    private func requireUnattachedRetainedHostSession(
        _ host: TerminalHostClient, key: String, processIdentifier: Int32, expected: RetainedTerminalProcess?,
    ) throws {
        for attempt in 0 ..< 2 {
            guard let current = try host.sessions().first(where: { $0.key == key }) else {
                throw HostClientError.rejected("retained process disappeared")
            }
            guard current.processIdentifier == processIdentifier,
                  let currentIdentity = TerminalProcessIdentity.capture(current.processIdentifier) else {
                throw HostClientError.rejected("retained process identity changed")
            }
            if let expected {
                guard currentIdentity == expected.identity,
                      RetainedTerminalProcessInspection.matches(expected) else {
                    throw HostClientError.rejected("retained process identity changed")
                }
            }
            guard current.attached else { return }
            if attempt == 0 {
                usleep(5000)
            }
        }
        throw HostClientError.rejected("retained process became attached")
    }

    private func openHostedProcess(
        _ host: TerminalHostClient,
        persistence: TerminalPersistence,
        configuration: TerminalLaunchConfiguration,
    ) throws -> TerminalHostClient.OpenResult? {
        switch persistence.creationPolicy {
        case .allowNewProcess:
            if requiresResourceStartControl, resourceStartAuthorization?.kind == .reattach {
                guard let existing = try host.reopen(key: persistence.key) else {
                    throw HostClientError.rejected("retained process disappeared")
                }
                return existing
            }
            let terminal = terminalView.getTerminal()
            return try host.open(
                key: persistence.key, executable: configuration.executable.path,
                arguments: configuration.arguments, environment: Self.processEnvironment(for: configuration),
                directory: configuration.workingDirectory.path,
                size: (terminal.cols, terminal.rows), orphanGrace: persistence.orphanGrace,
                startTicket: resourceStartAuthorization?.ticket,
            )
        case .existingProcessOnly, .requireExistingProcess:
            let existing = try host.reopen(key: persistence.key)
            if existing == nil, persistence.creationPolicy == .requireExistingProcess {
                throw HostClientError.rejected("retained process disappeared")
            }
            return existing
        }
    }

    /// Signals the hosted process group; false when this terminal runs its process locally.
    func signalHostedSession(_ signal: Int32) -> Bool {
        guard let hostedSession, let host = hostedSession.remote?.client ?? host, isRunning else { return false }
        do {
            try host.signal(key: hostedSession.key, signal)
            return true
        } catch {
            TerminalHostClient.logger.error("hosted signal failed: \(String(describing: error), privacy: .public)")
            // A failed acknowledgement does not prove whether the native process received
            // the signal. Preserve its input/output attachment; lifecycle waits for an
            // observed exit and reports a stop timeout instead of killing the proxy.
            return true
        }
    }

    /// Protocol v2 subscribes over the socket, the default since TC#83; the attach client
    /// remains selectable (`cockpit.terminal.host-direct-stream` = false) until it is removed.
    private func attachHosted(
        _ host: TerminalHostClient, result: TerminalHostClient.OpenResult, key: String, directory: URL,
    ) {
        guard host.usesDirectStream else {
            let attach = host.attachCommand(key: key, offset: result.offset)
            TerminalDescriptorInheritance.markAllCloseOnExec()
            terminalView.startProcess(
                executable: attach.path, args: attach.arguments, environment: attach.environment,
                execName: "TerminalCockpitPTYHost", currentDirectory: directory.path,
            )
            return
        }
        let exit: @MainActor (Int32) -> Void = { [weak self] status in
            guard let self else { return }
            processTerminated(source: terminalView, exitCode: status)
        }
        guard host.attachesInBackground else {
            do {
                try terminalView.attachHostStream(
                    paths: host.paths, key: key, offset: result.offset, timeout: host.timeout, exit: exit,
                )
            } catch {
                TerminalHostClient.logger.error("direct attach failed: \(String(describing: error), privacy: .public)")
            }
            return
        }
        let attachment = HostStream.Attachment(
            paths: host.paths, key: key, offset: result.offset, size: (0, 0), timeout: host.timeout,
            expectedProcess: result.processIdentifier, pendingReplay: result.pendingReplay, replaysOnGap: true,
        )
        terminalView.attachHostStreamInBackground(attachment, queue: host.attachQueue ?? .shared, exit: exit)
    }
}
