import CoreDomain
import Foundation
import PerformanceSupport
import RemoteSessionHostAdapter
import TerminalAPI

/// light-host as the second site of the remote session host (ADR 0063, delegation 3d7927fd): light workers
/// (mechanical work or a Haiku model) may run on light-host, Inhouse or this Mac; other workers, routine work
/// with build included, only on Inhouse or this Mac. Which one comes first is the measured load
/// (delegation 8a026ada, `RemoteSiteRanking`): this Mac counts like a site, hosts under 80 % first.
/// A site that is busy or unreachable passes the worker on, and with no site left it starts on this Mac
/// as before. A delegation's `placement: local` skips every site.
extension CockpitRemoteWorkers {
    nonisolated static let light-hostEnabledKey = "cockpit.remote.light-host.workers"

    static var isMac99Enabled: Bool {
        UserDefaults.cockpit.bool(forKey: light-hostEnabledKey)
    }

    /// The sites a new worker tries, in order; empty keeps it here.
    static func candidateSites(
        light: Bool, local: Bool = false, requirements: RemoteTaskRequirements = .none,
        workingDirectory: URL? = nil,
        allSites: [RemoteSessionService] = RemoteSessionService.all,
    ) -> [RemoteSessionService] {
        let effective = mergedRequirements(requirements, workingDirectory: workingDirectory)
        if light, isMac99Enabled, !local,
           let reason = RemoteHostSite.light-host().refusalReason(for: effective) {
            logger.notice("light-host skipped: \(reason, privacy: .public)")
        }
        return siteNames(
            light: light, light-host: isMac99Enabled, inhouse: isEnabled, local: local,
            requirements: effective, sites: allSites.map(\.site),
        ).compactMap { name in
            allSites.first { $0.site.name == name }
        }
    }

    /// `local` (the delegator asked for this Mac) allows no site at all, whatever the switches say.
    /// Sites that cannot satisfy `requirements` (pushable remote or build tools, TC#205) are excluded.
    nonisolated static func siteNames(
        light: Bool, light-host: Bool, inhouse: Bool, local: Bool = false,
        requirements: RemoteTaskRequirements = .none,
        sites: [RemoteHostSite] = [.light-host(), .inhouse()],
    ) -> [String] {
        guard !local else { return [] }
        var names: [String] = []
        if light, light-host {
            names.append(RemoteHostSite.light-host().name)
        }
        if inhouse {
            names.append(RemoteHostSite.inhouse().name)
        }
        return names.filter { name in
            sites.first { $0.name == name }?.supports(requirements) ?? false
        }
    }

    /// Builds the placement policy request. `placesWorker` is false on restores and runtime switches so a
    /// local tile never migrates to a remote site when its provider or model changes (TC#205).
    nonisolated static func placementRequest(
        placesWorker: Bool, resumes: Bool, sites: [RemoteSessionService], worker: Bool,
        projectAllowed: Bool, requiresLocal: Bool, runtime: RemoteRuntime = .claude, requiresLogin: Bool = true,
    ) -> RemotePlacementPolicy.Request {
        RemotePlacementPolicy.Request(
            enabled: placesWorker && !sites.isEmpty && !resumes,
            isWorker: worker, isProjectLead: !worker, usesAPIAccount: false,
            projectAllowed: projectAllowed, runtime: runtime,
            requiresLogin: requiresLogin, requiresLocal: requiresLocal,
        )
    }

    /// Evaluates whether a Claude launch may place on a remote site (used by AppShell tests without
    /// importing `RemoteSessionHostAdapter` directly).
    nonisolated static func allowsNewRemotePlacement(
        placesWorker: Bool, resumes: Bool, requiresLocal: Bool,
    ) -> Bool {
        let request = placementRequest(
            placesWorker: placesWorker, resumes: resumes, sites: [RemoteSessionService.light-host],
            worker: true, projectAllowed: true, requiresLocal: requiresLocal,
        )
        return RemotePlacementPolicy().candidate(request) == .remote
    }

    /// Thread-safe mirror of persisted `placement == .local` tile IDs so synchronous OpenCode placement
    /// reads durable local-placement intent without hopping to the main actor (TC#205).
    final class LocalTileMirror: @unchecked Sendable {
        private let lock = NSLock()
        private var tiles = Set<SessionID>()

        func set(_ local: Bool, for tileID: SessionID) {
            lock.withLock {
                if local {
                    tiles.insert(tileID)
                } else {
                    tiles.remove(tileID)
                }
            }
        }

        func replace(with ids: Set<SessionID>) {
            lock.withLock { tiles = ids }
        }

        func contains(_ tileID: SessionID) -> Bool {
            lock.withLock { tiles.contains(tileID) }
        }
    }

    nonisolated static let localTileMirror = LocalTileMirror()

    nonisolated static func hasPersistedLocalPlacement(_ tileID: SessionID) -> Bool {
        localTileMirror.contains(tileID)
    }

    /// Pure durable check across parent links, external worker links and orchestrator records (TC#205).
    static func persistedRequiresLocal(
        _ tileID: SessionID,
        links: [SessionID: WorkerLink],
        externalLinks: [SessionID: ExternalWorkerLink],
        orchestratorWorkers: [String: OrchestratorWorker],
    ) -> Bool {
        if links[tileID]?.placement == .local || externalLinks[tileID]?.placement == .local {
            return true
        }
        return orchestratorWorkers.values.contains { $0.tile == tileID.rawValue && $0.placement == .local }
    }

    /// Combines the transient start note with durable worker links so `placement: local` outlives
    /// `forgetLaunch`, runtime switches and app restarts (TC#205).
    static func resolvedRequiresLocal(_ tileID: SessionID) async -> Bool {
        if launchHint(tileID)?.requiresLocal == true || hasPersistedLocalPlacement(tileID) {
            return true
        }
        return await MainActor.run {
            persistedRequiresLocal(
                tileID,
                links: CockpitWorkerLinks.shared.links,
                externalLinks: CockpitWorkerLinks.shared.externalLinks,
                orchestratorWorkers: CockpitOrchestratorWorkers.all(),
            )
        }
    }

    /// Task requirements from the start note, persisted worker contract and working directory (`#205`, `#266`).
    static func resolvedRequirements(
        _ tileID: SessionID, workingDirectory: URL? = nil,
    ) async -> RemoteTaskRequirements {
        let base: RemoteTaskRequirements
        if let noted = launchHint(tileID)?.requirements {
            base = noted
        } else {
            let contract = await MainActor.run { CockpitWorkerLinks.shared.links[tileID]?.contract }
            base = requirements(for: contract)
        }
        return mergedRequirements(base, workingDirectory: workingDirectory)
    }

    nonisolated static func requirements(
        for contract: DelegationContract?, task: String? = nil, workingDirectory: URL? = nil,
    ) -> RemoteTaskRequirements {
        RemoteTaskRequirements.infer(
            acceptanceCriteria: contract?.acceptanceCriteria ?? [],
            checkBudget: contract?.checkBudget,
            task: task,
            workingDirectory: workingDirectory,
        )
    }

    /// The class the worker was started with, known before its link binds (`CockpitWorkerLinks`); the
    /// start's own note wins, because it also carries a delegator's `placement`.
    static func launchClass(_ tileID: SessionID) async -> DelegationTaskClass? {
        if let noted = launchHint(tileID)?.taskClass {
            return noted
        }
        return await MainActor.run {
            CockpitWorkerLinks.shared.launchClasses[tileID] ?? CockpitWorkerLinks.shared.links[tileID]?.taskClass
        }
    }

    /// The first site that takes the session, in the order of their load and this Mac's; nil when this
    /// Mac comes first or no site takes it. A site that refuses or fails has started nothing, so the
    /// next one, or this Mac, may still run it. Blocks on `ssh`.
    static func firstPlacement(
        _ local: TerminalLaunchConfiguration, on sites: [RemoteSessionService], launch: RemoteSessionService.Launch,
        request: RemotePlacementPolicy.Request, requirements: RemoteTaskRequirements = .none,
        prefersLocal: Bool = false,
    ) -> (configuration: TerminalLaunchConfiguration, service: RemoteSessionService)? {
        let (ordered, line) = ranked(sites, prefersLocal: prefersLocal)
        logger.notice("\(launch.key, privacy: .public) placement: \(line, privacy: .public)")
        for service in ordered {
            let site = service.site.name
            if let refusal = service.site.refusalReason(for: requirements) {
                logger.notice("\(launch.key, privacy: .public) \(site, privacy: .public): \(refusal, privacy: .public)")
                continue
            }
            do {
                let placed = try service.place(local, launch: launch, request: request)
                let reason = placed.reason
                logger.notice("\(launch.key, privacy: .public) \(site, privacy: .public): \(reason, privacy: .public)")
                noteSignIn(reason, site: service.site, launch: launch)
                if let configuration = placed.configuration {
                    return (configuration, service)
                }
            } catch {
                let failure = String(describing: error)
                logger.error("\(launch.key, privacy: .public) not on \(site, privacy: .public): \(failure)")
            }
        }
        LocalHostLoad.shared.notePlaced()
        return nil
    }

    /// The sites to try before this Mac, by load (`RemoteSiteRanking`), and the log line of the choice.
    /// When `prefersLocal` is true (`#214`: Mac lead with `placement: auto`), this Mac stays the target
    /// while its CPU is below `RemoteSiteRanking.target` (80 %).
    static func ranked(
        _ sites: [RemoteSessionService], prefersLocal: Bool = false,
    ) -> (sites: [RemoteSessionService], line: String) {
        guard !sites.isEmpty else { return ([], RemoteSiteRanking.localName) }
        let localBusy = LocalHostLoad.shared.busy()
        if prefersLocal, let localBusy, localBusy < RemoteSiteRanking.target {
            let line = RemoteSiteRanking.describe(
                local: localBusy, sites: [], chosen: "\(RemoteSiteRanking.localName) (Mac-Lead)",
            )
            return ([], line)
        }
        let readings = RemoteHostLoadMonitor.shared.readings(for: sites.map(\.site))
        let loads = sites.map { service in
            readings.first { $0.site == service.site.name }?.load
                ?? RemoteSiteRanking.Load(name: service.site.name, cpuBusy: nil)
        }
        let order = RemoteSiteRanking.order(local: localBusy, sites: loads)
        let chosen: [RemoteSessionService] = order.compactMap { target in
            guard case let .site(name) = target else { return nil }
            return sites.first { $0.site.name == name }
        }
        let first = chosen.first?.site.name ?? RemoteSiteRanking.localName
        return (chosen, RemoteSiteRanking.describe(local: localBusy, sites: loads, chosen: first))
    }

    /// Light work needs no Xcode, Computer Use or Chromium: the mechanical class, or a Haiku model the
    /// requester chose. Routine work may contain a build and stays on this Mac or Inhouse.
    nonisolated static func isLight(taskClass: DelegationTaskClass?, model: String?) -> Bool {
        if taskClass == .mechanical {
            return true
        }
        return model?.lowercased().contains("haiku") == true
    }
}

/// This Mac's CPU use, 0…1, as the shared host rule measures it (`HostCPUTicks`): since the previous
/// reading when it is between 5 s and 5 min old, else over one second. A reading under 5 s old is
/// reused. Blocks up to a second; never on the main actor.
final class LocalHostLoad: @unchecked Sendable {
    static let shared = LocalHostLoad()

    private let lock = NSLock()
    private var previous: (ticks: HostCPUTicks, at: Date)?
    private var last: (value: Double, at: Date)?
    /// Workers started here lately; each counts `RemoteHostLoadMonitor.placementEstimate` for a minute,
    /// until its own load shows in a reading.
    private var placements: [Date] = []

    func notePlaced(now: Date = Date()) {
        lock.withLock { placements = placements.filter { now.timeIntervalSince($0) < 60 } + [now] }
    }

    private func withPlacements(_ value: Double, now: Date) -> Double {
        let recent = lock.withLock { placements.filter { now.timeIntervalSince($0) < 60 }.count }
        return min(1, value + Double(recent) * RemoteHostLoadMonitor.placementEstimate)
    }

    func busy(now: Date = Date()) -> Double? {
        if let cached = lock.withLock({ last.flatMap { now.timeIntervalSince($0.at) < 5 ? $0.value : nil } }) {
            return withPlacements(cached, now: now)
        }
        let earlier = lock.withLock {
            previous.flatMap { (5 ... 300).contains(now.timeIntervalSince($0.at)) ? $0.ticks : nil }
        }
        let start = earlier ?? HostCPUTicks.current()
        if earlier == nil {
            Thread.sleep(forTimeInterval: 1)
        }
        guard let start, let end = HostCPUTicks.current() else { return nil }
        let measured = Date()
        lock.withLock { previous = (end, measured) }
        guard let percent = end.busyPercent(since: start) else { return nil }
        lock.withLock { last = (percent / 100, measured) }
        return withPlacements(percent / 100, now: measured)
    }
}
