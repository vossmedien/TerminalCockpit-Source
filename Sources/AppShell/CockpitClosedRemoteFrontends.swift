import CoreDomain
import Foundation
import RemoteSessionHostAdapter
import TerminalHostProtocol
import TerminalSwiftTermAdapter

/// The CLI of a closed tile recorded on another Mac (ADR 0063). Its host there keeps the process, no
/// attach here reaches it, and the remote clean-up waits for that process to end: the cancelled worker
/// 40975d9e (tile FA8DE5B0) held its Claude CLI on Inhouse four days after its report (TC#113,
/// 03.12.2026). The local sweep only asks this Mac's host, so closed remote tiles get the same rule here.
enum CockpitClosedRemoteFrontends {
    /// SIGTERM, then SIGKILL; only the host's inventory without the process confirms a stop.
    static let termWait: TimeInterval = 10
    static let killWait: TimeInterval = 5

    struct Host {
        var sessions: () throws -> [HostSessionInfo]
        var signal: (_ key: String, _ signal: Int32, _ process: Int32) throws -> Void
        var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    }

    enum Outcome: Equatable {
        /// The host runs nothing under the key, or it ended without a signal of this stop.
        case absent
        /// A client is attached: the tile was reopened meanwhile and owns the process again.
        case attached
        case stopped(signal: Int32)
        case unconfirmed
    }

    /// Ends the process the host runs under `key`, addressed by key and process ID so a later process
    /// under the same key is never hit. A reopen attaches to the same process (`resume`), so an attached
    /// client stops the stop before each signal. Polls every half second up to the wait of each signal.
    static func stop(key: String, host: Host) throws -> Outcome {
        guard let first = try host.sessions().first(where: { $0.key == key }) else { return .absent }
        let process = first.processIdentifier
        for (signal, wait) in [(SIGTERM, termWait), (SIGKILL, killWait)] {
            guard let current = try host.sessions().first(where: { $0.key == key && $0.processIdentifier == process })
            else { return .absent }
            guard !current.attached else { return .attached }
            do {
                try host.signal(key, signal, process)
            } catch HostClientError.rejected {
                // Gone or replaced meanwhile: this stop sent nothing.
                return .absent
            }
            var waited: TimeInterval = 0
            while true {
                if try !host.sessions().contains(where: { $0.key == key && $0.processIdentifier == process }) {
                    return .stopped(signal: signal)
                }
                guard waited < wait else { break }
                host.pause(0.5)
                waited += 0.5
            }
        }
        return .unconfirmed
    }

    /// One remote pass at a time; it runs beside the housekeeping step, which it never holds up.
    @MainActor static var running = false

    /// The records of closed tiles, read off the main actor; one registry read per sweep.
    static func closedRecords(_ closed: Set<UUID>) async -> [RemoteSessionRecord] {
        guard !closed.isEmpty else { return [] }
        return await Task.detached(priority: .utility) {
            RemoteSessionRegistry.standard.all().filter { closed.contains($0.tileID) }
        }.value
    }

    /// Stops each record's process on its site; a site or record that fails is logged and asked again
    /// at the next sweep.
    static func stopAll(_ records: [RemoteSessionRecord]) async -> [(RemoteSessionRecord, Outcome)] {
        guard !records.isEmpty, let local = TerminalHostClient.bundled() else { return [] }
        return await Task.detached(priority: .utility) {
            var results: [(RemoteSessionRecord, Outcome)] = []
            for service in RemoteSessionService.all {
                let own = records.filter { $0.site == service.site.name }
                guard !own.isEmpty else { continue }
                let client = local.remote(socketDirectory: service.site.terminalHost.socketDirectory)
                let host = Host(
                    sessions: { try client.sessions() },
                    signal: { key, signal, process in try client.signal(key: key, signal, process: process) },
                )
                // One look per site: a record stays until the clean-up there, its process mostly gone.
                let hosted: Set<String>
                do {
                    try service.connect()
                    hosted = try Set(client.sessions().map(\.key))
                } catch {
                    logSkip(service.site.name, error)
                    continue
                }
                for record in own where hosted.contains(record.key) {
                    do {
                        try results.append((record, stop(key: record.key, host: host)))
                    } catch {
                        logSkip(service.site.name, error)
                    }
                }
            }
            return results
        }.value
    }

    private static func logSkip(_ site: String, _ error: any Error) {
        CockpitOrchestrationLog.logger.notice("""
        orphan cli sweep on \(site, privacy: .public) skipped: \(error.localizedDescription, privacy: .public)
        """)
    }
}

extension CockpitRootView {
    /// Closed tiles (not visible, nothing running, no restore or reopen) whose CLI runs on another Mac.
    func stopClosedRemoteFrontends(_ detached: [WorkspaceSession]) async {
        guard !CockpitClosedRemoteFrontends.running else { return }
        let closed = Set(detached.filter { !workspaceTiles.isVisible($0.id) }.map(\.id.rawValue))
        let records = await CockpitClosedRemoteFrontends.closedRecords(closed)
        // Checked again after the read: a reopen meanwhile owns the process.
        let still = records.filter { record in
            allWorkspaceSessions.first { $0.id.rawValue == record.tileID }.map {
                !workspaceTiles.isVisible($0.id) && endsDetachedFrontend($0)
            } == true
        }
        guard !still.isEmpty else { return }
        CockpitClosedRemoteFrontends.running = true
        Task { @MainActor in
            defer { CockpitClosedRemoteFrontends.running = false }
            for (record, outcome) in await CockpitClosedRemoteFrontends.stopAll(still) {
                noteClosedRemoteStop(record, outcome)
            }
        }
    }

    private func noteClosedRemoteStop(_ record: RemoteSessionRecord, _ outcome: CockpitClosedRemoteFrontends.Outcome) {
        let delegation = CockpitWorkerLinks.shared.links[SessionID(rawValue: record.tileID)]?.delegationID
            ?? CockpitRemovedWorktrees.delegationID(ofWorktree: record.workspace.directory) ?? "-"
        let tile = record.tileID.uuidString
        switch outcome {
        case .absent, .attached:
            return
        case let .stopped(signal):
            CockpitOrchestrationLog.logger.notice("""
            orphan cli of closed tile \(tile, privacy: .public) stopped on \(record.site, privacy: .public) \
            (delegation \(delegation, privacy: .public), signal \(signal, privacy: .public))
            """)
        case .unconfirmed:
            CockpitOrchestrationLog.logger.notice("""
            orphan cli of closed tile \(tile, privacy: .public) on \(record.site, privacy: .public) \
            not confirmed stopped (delegation \(delegation, privacy: .public))
            """)
        }
    }
}
