import Foundation
import os
import TerminalAPI

/// Runs sessions on another Mac (ADR 0063): places a new launch, reattaches a recorded one, and
/// keeps each one's relay, commits and transcript in step with this Mac. Every call that talks to
/// the other Mac blocks; callers run it off the main actor.
public final class RemoteSessionService: @unchecked Sendable {
    public struct Launch: Sendable {
        public let tileID: UUID
        public let key: String
        public let configurationDirectory: String
        public let mirroredFolders: [String]
        /// Read-only reference folders (rules) the worker reads by path; copied there once per run.
        public let referenceFolders: [String]
        public let helper: URL
        public let runtime: RemoteRuntime
        /// Folders this Mac writes before each start and the process there reads (OpenCode's tile and
        /// account configuration); copied there before every start, never back.
        public let pushedFolders: [String]

        /// `configurationDirectory` is Claude's account folder, or OpenCode's account home.
        public init(
            tileID: UUID, key: String, configurationDirectory: String, mirroredFolders: [String],
            referenceFolders: [String], helper: URL, runtime: RemoteRuntime = .claude, pushedFolders: [String] = [],
        ) {
            self.tileID = tileID
            self.key = key
            self.configurationDirectory = configurationDirectory
            self.mirroredFolders = mirroredFolders
            self.referenceFolders = referenceFolders
            self.helper = helper
            self.runtime = runtime
            self.pushedFolders = pushedFolders
        }
    }

    public static let inhouse = RemoteSessionService(site: .inhouse(), registry: .standard)
    public static let light-host = RemoteSessionService(site: .light-host(), registry: .standard)
    public static let all = [inhouse, light-host]

    /// The service of the site a tile is recorded on. A record of a site this build does not know
    /// throws: the tile then starts nowhere rather than on the wrong Mac.
    public static func recorded(_ tileID: UUID) throws
        -> (service: RemoteSessionService, record: RemoteSessionRecord)? {
        guard let record = RemoteSessionRegistry.standard.record(for: tileID) else { return nil }
        guard let service = all.first(where: { $0.site.name == record.site }) else {
            throw RemoteCommandError(command: "site \(record.site)", status: 2)
        }
        return (service, record)
    }

    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "RemoteSession")

    public let site: RemoteHostSite
    public let registry: RemoteSessionRegistry
    let link: RemoteHostLink
    let callbacks = RemoteCallbackServer()
    let maintenance = DispatchQueue(label: "de.exampleorg.TerminalCockpit.remote-sessions", qos: .utility)
    private let lock = NSLock()
    private var provisionedHelper: URL?
    private var copiedReferences: Set<String> = []
    /// Confined to `maintenance`.
    var maintenanceRunning = false
    var maintenanceTimer: DispatchSourceTimer?

    public init(site: RemoteHostSite, registry: RemoteSessionRegistry) {
        self.site = site
        self.registry = registry
        link = RemoteHostLink(site: site)
    }

    /// The remote launch for a new session, or nil when it stays here (`reason` says why).
    public func place(
        _ local: TerminalLaunchConfiguration, launch: Launch, request: RemotePlacementPolicy.Request,
        policy: RemotePlacementPolicy? = nil,
    ) throws -> (configuration: TerminalLaunchConfiguration?, reason: String) {
        let policy = policy ?? RemotePlacementPolicy(maximumSessions: site.maximumSessions)
        guard policy.candidate(request) == .remote else { return (nil, "\(policy.candidate(request))") }
        try connectForPlacement(helper: launch.helper)
        let state = try RemoteHostProbe(site: site).state(
            configurationDirectory: launch.configurationDirectory, runtime: launch.runtime,
        )
        RemoteHostLoadMonitor.shared.record(state, site: site)
        let decision = policy.decide(request, state: state)
        guard decision == .remote else { return (nil, "\(decision)") }
        let sync = RemoteWorkspaceSync(site: site)
        let workspace = try sync.workspace(for: local.workingDirectory.path)
        // The project's pinned linters and generators (`.build/tools`) live in its main checkout only.
        let tools = URL(fileURLWithPath: workspace.localRepository).deletingLastPathComponent()
            .appending(path: ".build/tools").path
        copyReferences(launch.referenceFolders + (FileManager.default.fileExists(atPath: tools) ? [tools] : []))
        try sync.prepare(workspace)
        var record = RemoteSessionRecord(
            tileID: launch.tileID, site: site.name, key: launch.key, token: RemoteSessionRegistry.newToken(),
            workspace: workspace, mirroredFolders: launch.mirroredFolders,
        )
        record.runtime = launch.runtime
        record.executable = launch.runtime == .openCode ? state.opencodePath : state.claudePath
        record.path = state.path
        record.temporaryDirectory = state.temporaryDirectory
        let configuration: TerminalLaunchConfiguration
        do {
            try prepareConfiguration(launch, workingDirectory: workspace.directory)
            configuration = try activate(local, record: record, state: state)
            try link.wakeHost()
            try registry.save(record)
        } catch {
            // Nothing ran in the fresh worktree yet; leaving it would refuse every later placement.
            callbacks.unregister(token: record.token)
            try? sync.remove(workspace)
            throw error
        }
        RemoteHostLoadMonitor.shared.notePlaced(on: site)
        let name = site.name
        Self.logger.notice("placed \(launch.key, privacy: .public) on \(name, privacy: .public)")
        return (configuration, "remote")
    }

    /// The shared rules folder above the project, which role instructions name by path; it is
    /// copied there once so those paths resolve on the other Mac too.
    public static func referenceFolders(above directory: URL) -> [String] {
        var current = directory.deletingLastPathComponent()
        while current.path != "/" {
            let rules = current.appending(path: "_Organisation/Codex/rules")
            if FileManager.default.fileExists(atPath: rules.path) {
                // Skills carry the build scripts the rules name (`inhouse-run`, `build-run`).
                let skills = current.appending(path: "_Organisation/Codex/skills").path
                return [rules.path] + (FileManager.default.fileExists(atPath: skills) ? [skills] : [])
            }
            current.deleteLastPathComponent()
        }
        return []
    }

    /// Brings this site's host socket here (`site.terminalHost`) for a caller that addresses a recorded
    /// process itself: the app ends the CLI of a closed tile there, which no attach here can reach.
    public func connect() throws {
        try link.ensure()
    }

    public func record(for tileID: UUID) -> RemoteSessionRecord? {
        registry.record(for: tileID)
    }

    /// Brings the transcript of a recorded tile up to date before the app reads it.
    public func refreshMirror(_ tileID: UUID) {
        guard let record = registry.record(for: tileID) else { return }
        RemoteTranscriptMirror(site: site).pull(record.mirroredFolders)
    }

    private func connectForPlacement(helper: URL) throws {
        // The link creates the local folder the relay socket lives in; `-R` connects to it only on use.
        try link.ensure()
        try callbacks.start(path: site.localRelaySocket)
        try provision(helper: helper)
        startMaintenance()
    }

    private func provision(helper bundled: URL) throws {
        // The site's own build of the helper lies next to the bundled one; missing, nothing starts there.
        let helper = bundled.deletingLastPathComponent().appendingPathComponent(site.helperName)
        let needed = lock.withLock { provisionedHelper != helper }
        if needed {
            try RemoteHostProvisioner(site: site).provision(helper: helper)
            lock.withLock { provisionedHelper = helper }
        }
    }

    private func activate(
        _ local: TerminalLaunchConfiguration, record: RemoteSessionRecord, state: RemoteHostState,
    ) throws -> TerminalLaunchConfiguration {
        let target = RemoteLaunchTranslator.Target(
            site: site, state: state, token: record.token, key: record.key, runtime: record.runtime ?? .claude,
        )
        let (configuration, commands) = try RemoteLaunchTranslator().translate(local, for: target)
        let tileID = record.tileID
        callbacks.register(token: record.token, .init(
            commands: commands,
            sync: { [weak self] in
                guard let self else { return }
                maintenance.async { self.pull(tileID) }
            },
            relayed: { [weak self] in self?.scheduleMirror(tileID) },
        ))
        return configuration
    }

    /// Claude's account answers there, or OpenCode's configuration copied over (no login database).
    private func prepareConfiguration(_ launch: Launch, workingDirectory: String) throws {
        switch launch.runtime {
        case .claude:
            try RemoteClaudeConfiguration(site: site).prepare(
                configurationDirectory: launch.configurationDirectory, workingDirectory: workingDirectory,
            )
        case .openCode:
            try RemoteTranscriptMirror(site: site).push(launch.pushedFolders)
        }
    }

    private func copyReferences(_ folders: [String]) {
        let runner = RemoteCommandRunner(site: site)
        for folder in folders where lock.withLock({ copiedReferences.insert(folder).inserted }) {
            let path = folder.hasSuffix("/") ? folder : folder + "/"
            _ = try? runner.remote(#"mkdir -p "$1""#, [path])
            _ = try? runner.run(
                "/usr/bin/rsync", [
                    "-a",
                    "--delete",
                    // Nothing that could hold a secret leaves this Mac (ADR 0063 §6).
                    "--exclude", ".env*", "--exclude", "*.pem", "--exclude", "*.key", "--exclude", ".git",
                    "--exclude", "__pycache__",
                    "-e",
                    "/usr/bin/ssh -o BatchMode=yes",
                    path,
                    "\(site.destination):\(RemoteTranscriptMirror.remotePath(path))",
                ],
                label: "rsync",
            )
        }
    }
}

extension RemoteSessionService {
    /// The launch of a recorded session; it never falls back to this Mac, where a second process
    /// could write the same conversation.
    public func resume(
        _ local: TerminalLaunchConfiguration, record: RemoteSessionRecord, launch: Launch,
    ) throws -> TerminalLaunchConfiguration {
        // Another CLI on the same tile (a runtime switch) would run with arguments it cannot read.
        guard (record.runtime ?? .claude) == launch.runtime else {
            throw RemoteCommandError(command: "resume \(launch.runtime.rawValue) on \(record.key)", status: 2)
        }
        // ADR 0063, stage 2: the process there may have outlived this app. Its relay comes back first,
        // before anything below can fail on an unreachable Mac, and maintenance rebuilds the tunnel
        // every 20 seconds even when this resume throws (TC#52, cause B).
        restoreRelay(local, record: record)
        startMaintenance()
        // Before anything can fail on an unreachable Mac: maintenance then mirrors the new conversation too.
        let record = try following(launch, record: record)
        try link.ensure()
        try provision(helper: launch.helper)
        let state = try RemoteHostProbe(site: site).state(
            configurationDirectory: launch.configurationDirectory, runtime: launch.runtime,
        )
        try prepareConfiguration(launch, workingDirectory: record.workspace.directory)
        RemoteTranscriptMirror(site: site).pull(record.mirroredFolders)
        // Same token and, from the same launch, the same relay names: this replaces the early registration.
        let configuration = try activate(local, record: record, state: state)
        try link.wakeHost()
        return configuration
    }

    /// The record with the folders of the conversation this launch starts (a runtime switch: another
    /// session, often another account folder, TC#167), saved on the maintenance queue so a concurrent
    /// `note` cannot write the earlier folders back. It waits for a running maintenance round. A record
    /// retired meanwhile is not written again.
    func following(_ launch: Launch, record: RemoteSessionRecord) throws -> RemoteSessionRecord {
        try maintenance.sync {
            guard let current = registry.record(for: record.tileID) else {
                return record.mirroring(launch.mirroredFolders)
            }
            let followed = current.mirroring(launch.mirroredFolders)
            if followed != current {
                try registry.save(followed)
            }
            return followed
        }
    }

    /// Registers a recorded session's relay token and command names and listens for it, from the record
    /// alone: no tunnel, probe or SSH call. A relay then answers as soon as the tunnel stands again.
    func restoreRelay(_ local: TerminalLaunchConfiguration, record: RemoteSessionRecord) {
        // Only the relay commands of this translation count; they do not depend on the CLI path, which a
        // record of stage 1 lacks. The launch itself is translated again with the probed state.
        let executable = record.executable ?? "/usr/bin/false"
        let recorded = RemoteHostState(
            cpuBusy: 0, gameMode: false, sessionCount: 0, claudePath: executable, path: record.path ?? "",
            temporaryDirectory: record.temporaryDirectory, accountSignedIn: true, opencodePath: executable,
        )
        do {
            _ = try activate(local, record: record, state: recorded)
            // The link creates this folder too; an unreachable Mac must not keep the listener away.
            try FileManager.default.createDirectory(
                atPath: site.localDirectory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700],
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: site.localDirectory)
            try callbacks.start(path: site.localRelaySocket)
        } catch {
            let key = record.key
            Self.logger.error(
                "relay of \(key, privacy: .public) not restored: \(String(describing: error), privacy: .public)",
            )
        }
    }
}
