import Darwin
import Foundation
import TerminalAPI

/// The other Mac's host and the process it runs for a tile; never inspected or signalled on this Mac.
struct HostedRemoteProcess {
    let client: TerminalHostClient
    let process: Int32
}

/// A session on another Mac (ADR 0063). The process runs in that Mac's host, reached through a
/// forwarded socket; this terminal runs the attach client as a local stand-in under the remote
/// process's own command line and folder, so every check of a tile's argv, folder and process
/// identity on this Mac reads the stand-in, never a foreign PID. Only prompt text stays on the other Mac
/// (`standInArguments`). The stand-in reconnects after a lost tunnel. Nothing here ever starts the
/// session's process on this Mac.
///
/// Connection, control reply and replay run on the attach queue (`TerminalRemoteAttach`). Until the
/// stand-in runs the tile is running under its key, has no process identifier and holds its input.
extension SwiftTermSession {
    func startRemote(
        _ configuration: TerminalLaunchConfiguration, persistence: TerminalPersistence, remote: TerminalRemoteHost,
    ) throws -> Bool {
        guard let host = host?.remote(socketDirectory: remote.socketDirectory) else {
            throw HostClientError.unavailable
        }
        // The launch was written for the other Mac; this Mac's environment must never reach it.
        guard !configuration.inheritsEnvironment, persistence.retainedProcess == nil,
              persistence.creationPolicy != .requireExistingProcess else {
            throw HostClientError.rejected("remote launch is not self-contained")
        }
        if requiresResourceStartControl, resourceStartAuthorization?.kind != .remote {
            throw HostClientError.rejected("remote start is not admitted")
        }
        let terminal = terminalView.getTerminal()
        let launch = TerminalRemoteLaunch(
            host: host, site: remote.name, persistence: persistence, configuration: configuration,
            environment: Self.processEnvironment(for: configuration), size: (terminal.cols, terminal.rows),
        )
        guard host.attachesInBackground else {
            try attachRemoteNow(launch)
            return true
        }
        attachRemoteInBackground(launch)
        return true
    }

    /// The way back (`cockpit.terminal.background-attach` = false): everything on the main actor.
    private func attachRemoteNow(_ launch: TerminalRemoteLaunch) throws {
        let started = ContinuousClock.now
        let result = try launch.open()
        let opened = ContinuousClock.now
        TerminalAttachMetrics.noteRemoteOpen(
            key: launch.key, control: opened - started, total: opened - started,
            bytes: result.replay.count, reattached: result.reattached,
        )
        if result.reattached {
            terminalView.feedRecordedOutput(result.replay)
        }
        TerminalAttachMetrics.noteRemoteFeed(key: launch.key, took: .now - opened, bytes: result.replay.count)
        startStandIn(launch, result)
    }

    private func attachRemoteInBackground(_ launch: TerminalRemoteLaunch) {
        let attach = TerminalRemoteAttach(
            launch, expectsReattach: remoteReattachExpected,
        ) { [weak self] attach, outcome in
            if case let .opened(opened) = outcome {
                TerminalAttachMetrics.noteRemoteOpen(
                    key: launch.key, control: opened.control, total: opened.total,
                    bytes: opened.replay.count, reattached: opened.result.reattached,
                )
            }
            guard let self, remoteAttach === attach else {
                attach.settle()
                return attach.resumeWaiters(.failure(CancellationError()))
            }
            remoteAttach(attach, reached: outcome)
        }
        remoteAttach = attach
        remoteStartFailure = nil
        terminalView.heldInput = []
        let isVisible: @MainActor () -> Bool = { [weak view = terminalView] in view?.isRendererActive ?? false }
        (launch.host.attachQueue ?? .remote).enqueue(label: launch.key, isVisible: isVisible, work: { [weak attach] in
            // Released with its tile: one that went away while its job waited never opens anything.
            attach?.run()
        })
    }

    private func remoteAttach(_ attach: TerminalRemoteAttach, reached outcome: TerminalRemoteAttach.Outcome) {
        switch outcome {
        case let .opened(opened):
            feedRemoteReplay(opened, of: attach)
        case let .failed(error):
            failRemoteAttach(attach, error)
        case let .stopped(signal):
            endRemoteAttach(attach, throwing: CancellationError())
            processTerminated(source: terminalView, exitCode: signal)
        }
    }

    /// The whole replay is queued for the parser before the stand-in can write a live byte.
    private func feedRemoteReplay(_ opened: TerminalRemoteAttach.Opened, of attach: TerminalRemoteAttach) {
        let started = ContinuousClock.now
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            self?.remoteAttach === attach && !attach.isStopping
        }
        guard isCurrent() else { return attach.settle() }
        terminalView.ingestReplay(opened.result.reattached ? opened.replay : [], isCurrent: isCurrent) { [weak self] in
            attach.settle()
            TerminalAttachMetrics.noteRemoteFeed(
                key: attach.launch.key, took: .now - started, bytes: opened.replay.count,
            )
            guard let self, isCurrent() else { return }
            remoteAttach = nil
            startStandIn(attach.launch, opened.result)
            terminalView.releaseHeldInput()
            attach.resumeWaiters(.success(()))
        }
    }

    /// `start` returned long ago: the reason shows in the tile, which ends like any lost attachment.
    private func failRemoteAttach(_ attach: TerminalRemoteAttach, _ error: any Error) {
        TerminalHostClient.logger.error("remote attach failed: \(String(describing: error), privacy: .public)")
        endRemoteAttach(attach, throwing: error)
        let reason = String(String.UnicodeScalarView(error.localizedDescription.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        }))
        terminalView.dataReceived(slice: Array("\r\n\(reason)\r\n".utf8)[...])
        processTerminated(source: terminalView, exitCode: HostStream.lostConnectionStatus)
    }

    private func endRemoteAttach(_ attach: TerminalRemoteAttach, throwing error: any Error) {
        remoteAttach = nil
        remoteStartFailure = error
        terminalView.heldInput = nil
        if terminalView.isRendererActive, terminalView.isRendererReplayInProgress {
            // The held renderer waited for a replay that ends here: show what was recorded.
            terminalView.rendererNeedsFullReplay = true
            terminalView.beginRendererReplay()
        }
        attach.settle()
        attach.resumeWaiters(.failure(error))
    }

    private func startStandIn(_ launch: TerminalRemoteLaunch, _ result: TerminalHostClient.OpenResult) {
        let (host, configuration) = (launch.host, launch.configuration)
        TerminalDescriptorInheritance.markAllCloseOnExec()
        terminalView.startProcess(
            executable: host.executable.path, args: Self.standInArguments(configuration.arguments),
            environment: host.remoteAttachCommand(key: launch.key, offset: result.offset),
            execName: configuration.executable.lastPathComponent,
            currentDirectory: configuration.workingDirectory.path,
        )
        let standIn = terminalView.process.shellPid
        guard isRunning, standIn > 0 else {
            TerminalHostClient.logger.error("remote stand-in did not start for \(launch.key, privacy: .public)")
            delegate?.terminalSession(self, didReceive: .terminated(exitCode: nil))
            return
        }
        hostedSession = (
            launch.key,
            standIn,
            result.reattached,
            .init(client: host, process: result.processIdentifier),
        )
        let summary = "\(result.reattached ? "reattached" : "started") \(launch.key) on \(launch.site) "
            + "pid \(result.processIdentifier), stand-in \(standIn)"
        TerminalHostClient.logger.notice("\(summary, privacy: .public)")
        bindStartedProcessIdentity()
        startedProcessIdentifier = standIn
        delegate?.terminalSession(self, didReceive: .started(processIdentifier: standIn))
    }

    /// Flags whose value is prompt text, inlined for the other Mac by `RemoteLaunchTranslator`.
    nonisolated static let promptFlags: Set<String> = ["--append-system-prompt", "--system-prompt"]
    nonisolated static let promptPlaceholder = "<prompt>"

    /// The remote command line with every prompt value replaced by a placeholder (TC#126): role text
    /// must not reach this Mac's process list, where a kill by pattern aimed at a phrase in it would end
    /// the stand-in. Nothing here needs the text: Claude's user-channel socket lives on the other Mac.
    nonisolated static func standInArguments(_ arguments: [String]) -> [String] {
        var result = arguments
        var index = result.startIndex
        while index < result.endIndex {
            let argument = result[index]
            if promptFlags.contains(argument), index + 1 < result.endIndex {
                result[index + 1] = promptPlaceholder
                index += 2
                continue
            }
            if let flag = promptFlags.first(where: { argument.hasPrefix($0 + "=") }) {
                result[index] = flag + "=" + promptPlaceholder
            }
            index += 1
        }
        return result
    }
}
