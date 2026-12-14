import CoreDomain
import Darwin
import Foundation
import ProjectFeature
import TerminalAPI
import TerminalHostProtocol
import TerminalSwiftTermAdapter

/// A hosted Codex CLI whose app server is provably gone can neither work nor be taken back by a
/// tile: nothing listens on the endpoint it was started against, and no client shows it. Such a
/// process only burns CPU (three of them ran since 29.–31.10.2026 with `attached: false`).
///
/// A tile that is merely not reattached yet keeps a server that answers, so the rule never depends
/// on attachment alone and never ends a process whose endpoint answers or cannot be judged.
@MainActor
enum CockpitHostedOrphanSweep {
    /// How long the same process must be seen unattached with a refused endpoint. A restore or a
    /// switch reattaches within seconds; two minutes covers a slow start and a candidate change
    /// without keeping a dead CLI alive for long.
    static let unattachedGrace: TimeInterval = 120
    /// A fresh CLI is never judged: its app server may still be starting.
    static let minimumProcessAge: TimeInterval = 300
    /// Keys whose dead endpoint was already seen, with the first sighting and that process.
    static var observed: [String: (pid: Int32, firstSeenAt: Date)] = [:]

    /// The whole decision, so a regression test can prove each fence without a live host.
    static func ends(
        attached: Bool, processIdentifier: Int32, arguments: [String]?, startedAt: Date?,
        firstSeenAt: Date?, endpoint: HostedRemoteEndpoint.Reachability, now: Date,
    ) -> Bool {
        guard !attached, processIdentifier > 0, let arguments, let startedAt,
              HostedRemoteEndpoint.isManagedRemoteCLI(arguments),
              now.timeIntervalSince(startedAt) >= minimumProcessAge,
              endpoint == .refused, let firstSeenAt,
              now.timeIntervalSince(firstSeenAt) >= unattachedGrace else { return false }
        return true
    }
}

extension CockpitRootView {
    /// Runs in the existing tile maintenance pass. Ends only processes whose endpoint refused on two
    /// sightings; a key whose tile may be restoring keeps its live server and stays untouched.
    func endOrphanedHostedCLIs(now: Date = Date()) async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              let host = TerminalHostClient.bundled() else { return }
        guard let inventory = try? await Task.detached(priority: .utility, operation: {
            try host.sessionsIfPresent() ?? []
        }).value else {
            // An unreachable host proves nothing; keep the observations and try again next pass.
            return
        }
        var observed: [String: (pid: Int32, firstSeenAt: Date)] = [:]
        for entry in inventory where !entry.attached {
            guard let identity = TerminalProcessIdentity.capture(entry.processIdentifier),
                  let arguments = RetainedTerminalProcessInspection.arguments(of: entry.processIdentifier),
                  let target = HostedRemoteEndpoint.target(arguments) else { continue }
            let startedAt = ProcessAncestry.startDate(of: entry.processIdentifier)
            let firstSeenAt = CockpitHostedOrphanSweep.observed[entry.key]
                .flatMap { $0.pid == entry.processIdentifier ? $0.firstSeenAt : nil } ?? now
            let reachability = await Task.detached(priority: .utility) {
                HostedRemoteEndpoint.reachability(target)
            }.value
            let ends = CockpitHostedOrphanSweep.ends(
                attached: entry.attached, processIdentifier: entry.processIdentifier, arguments: arguments,
                startedAt: startedAt, firstSeenAt: firstSeenAt, endpoint: reachability, now: now,
            )
            guard ends else {
                observed[entry.key] = (entry.processIdentifier, firstSeenAt)
                continue
            }
            // The same process must still be there right before the signal; a restart in between
            // keeps its own process.
            guard TerminalProcessIdentity.capture(entry.processIdentifier) == identity,
                  (try? host.signal(key: entry.key, SIGTERM, process: entry.processIdentifier)) != nil else {
                observed[entry.key] = (entry.processIdentifier, firstSeenAt)
                continue
            }
            let line = "ended orphaned hosted CLI \(entry.key); pid \(entry.processIdentifier); no app server"
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        }
        CockpitHostedOrphanSweep.observed = observed
    }
}
