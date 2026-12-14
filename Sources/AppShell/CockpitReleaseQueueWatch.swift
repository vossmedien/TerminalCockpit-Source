import CoreDomain
import Foundation
import GitWorkspaceAdapter
import ReleaseChannelFeature

/// The release queue watch's state per channel (TC#212), keyed by the channel directory, in the cockpit defaults:
/// a restart neither wakes a lead again for the same queue state nor repeats the alarm. Unreadable reads empty.
/// For an E2E run the thresholds can be shortened in minutes (`release.queueWatch.wakeAfterMinutes`,
/// `release.queueWatch.alarmAfterMinutes`, also as start arguments); the defaults stay 30 and 60 min.
enum CockpitReleaseQueueWatch {
    static let stateKey = "release.queueWatch.state"
    static let wakeKey = "release.queueWatch.wakeAfterMinutes"
    static let alarmKey = "release.queueWatch.alarmAfterMinutes"
    /// The last delivery seen per channel: the channel keeps only its latest candidate (TC#212).
    static let deliveredKey = "release.queueWatch.delivered"

    static func load(_ defaults: UserDefaults = .cockpit) -> [String: ReleaseQueueWatchState] {
        defaults.data(forKey: stateKey)
            .flatMap { try? JSONDecoder().decode([String: ReleaseQueueWatchState].self, from: $0) } ?? [:]
    }

    static func save(_ states: [String: ReleaseQueueWatchState], _ defaults: UserDefaults = .cockpit) {
        defaults.set(try? JSONEncoder().encode(states), forKey: stateKey)
    }

    static func threshold(_ key: String, fallback: TimeInterval, _ defaults: UserDefaults = .cockpit) -> TimeInterval {
        let minutes = defaults.double(forKey: key)
        return minutes > 0 ? minutes * 60 : fallback
    }

    static func deliveries(_ defaults: UserDefaults = .cockpit) -> [String: ReleaseUndeliveredCommits.Delivery] {
        defaults.data(forKey: deliveredKey).flatMap {
            try? JSONDecoder().decode([String: ReleaseUndeliveredCommits.Delivery].self, from: $0)
        } ?? [:]
    }

    /// Keeps each channel's delivered candidate, so the backlog stays measurable after a newer candidate opens
    /// or is rejected; a channel not read in this pass keeps its entry.
    static func rememberDeliveries(_ channels: [Channel], _ defaults: UserDefaults = .cockpit) {
        let known = deliveries(defaults)
        var next = known
        for channel in channels {
            if let delivery = ReleaseUndeliveredCommits.delivered(channel.state) {
                next[channel.key] = delivery
            }
        }
        if next != known {
            defaults.set(try? JSONEncoder().encode(next), forKey: deliveredKey)
        }
    }

    /// One project's channel as the watch reads it; nil for a project without a channel.
    struct Channel: Sendable {
        let key: String
        let project: ProjectID
        let name: String
        let state: ReleaseChannelState
        /// The repository root the channel belongs to, for the delivered-entry reads (TC#346).
        var root: URL?
    }

    /// Reads every listed project's channel once; projects sharing one repository count once.
    static func channels(_ projects: [(id: ProjectID, name: String, path: String)]) -> [Channel] {
        var seen = Set<String>()
        return projects.compactMap { project in
            guard let store = try? ReleaseChannelStore.locate(URL(fileURLWithPath: project.path, isDirectory: true)),
                  store.exists, seen.insert(store.directory.path).inserted,
                  let state = try? store.read() else { return nil }
            return Channel(
                key: store.directory.path, project: project.id, name: project.name, state: state,
                root: store.projectRoot,
            )
        }
    }

    /// The release strip's summary with the undelivered commits, through the native Git adapter.
    static func summary(projectPath: String) async -> ReleaseChannelSummary? {
        let remembered = deliveries()
        return await ReleaseChannelSummary.load(projectPath: projectPath, executor: GitProcessExecutor()) {
            remembered[$0]
        }
    }
}

extension CockpitRootView {
    /// Once per watchdog slot: an accepted queue entry waiting without lease and open candidate wakes the project's
    /// lead once per queue state after 30 min (without a bound lead, a visible chat line instead); 60 min after
    /// the wake without lease, the orchestrator's chat shows a visible release alarm once. Under the launch hold
    /// or a global stop nothing runs; a project stop leaves that project's state untouched.
    func watchReleaseQueues(now: Date = Date()) async {
        guard isPrimaryWindow, didBootstrapWorkspace, !recoveryDecisionGate.holdsAutomaticWork,
              !CockpitGlobalStopPolicy.shared.isStopped else { return }
        let projects = projectController.listedProjects.map { (id: $0.id, name: $0.name, path: $0.canonicalPath) }
        var channels = await Task.detached(priority: .utility) { CockpitReleaseQueueWatch.channels(projects) }.value
        channels = await retireDeliveredEntries(channels, now: now)
        CockpitReleaseQueueWatch.rememberDeliveries(channels)
        let states = CockpitReleaseQueueWatch.load()
        // A channel not read in this pass (folder unreadable for now) keeps its state.
        var next = states.filter { key, _ in !channels.contains { $0.key == key } }
        let wakeAfter = CockpitReleaseQueueWatch.threshold(
            CockpitReleaseQueueWatch.wakeKey, fallback: ReleaseQueueWatch.wakeAfter,
        )
        let alarmAfter = CockpitReleaseQueueWatch.threshold(
            CockpitReleaseQueueWatch.alarmKey, fallback: ReleaseQueueWatch.alarmAfter,
        )
        for channel in channels {
            let previous = states[channel.key] ?? .init()
            guard !CockpitScopeStopLatch.shared.isStopped(project: channel.project) else {
                if previous != ReleaseQueueWatchState() {
                    next[channel.key] = previous
                }
                continue
            }
            let step = ReleaseQueueWatch.step(
                previous, channel: channel.state, now: now, wakeAfter: wakeAfter, alarmAfter: alarmAfter,
            )
            if step.state != ReleaseQueueWatchState() {
                next[channel.key] = step.state
            }
            await announceReleaseQueueStep(step, channel: channel, now: now)
        }
        if next != states {
            CockpitReleaseQueueWatch.save(next)
        }
    }

    /// TC#346: per channel not stopped, queued entries the base already delivered leave the queue with a history
    /// line; the channel is read again afterwards, so the wake and the alarm see the cleaned queue.
    private func retireDeliveredEntries(
        _ channels: [CockpitReleaseQueueWatch.Channel], now: Date,
    ) async -> [CockpitReleaseQueueWatch.Channel] {
        let board = CockpitBoardOverviewSource.shared
        let closed: [(String, Int)] = board.isConnected && !board.readFailed
            ? board.entries.filter(\.item.isClosed).map {
                ($0.item.reference.repository.lowercased(), $0.item.reference.number)
            }
            : []
        var result: [CockpitReleaseQueueWatch.Channel] = []
        for channel in channels {
            guard let root = channel.root, channel.state.queue.contains(where: { $0.status == .queued }),
                  !CockpitScopeStopLatch.shared.isStopped(project: channel.project),
                  CockpitReleaseDeliveredEntries.isDue(channel, closed: closed, now: now) else {
                result.append(channel)
                continue
            }
            let retired = await Task.detached(priority: .utility) {
                await CockpitReleaseDeliveredEntries.retire(channel, root: root, closed: closed, now: now)
            }.value
            result.append(retired ?? channel)
        }
        return result
    }

    /// The step's wake (the lead, or a visible chat line without one) and its alarm in the orchestrator's chat.
    private func announceReleaseQueueStep(
        _ step: ReleaseQueueWatchStep, channel: CockpitReleaseQueueWatch.Channel, now: Date,
    ) async {
        if step.wake {
            let text = ReleaseQueueWatch.wakeText(project: channel.name, waiting: step.waiting, now: now)
            if !wakeReleaseLead(channel.project, text: text) {
                await orchestration?.noteInChat(text, visible: true)
            }
            CockpitOrchestrationLog.logger.notice("release queue wake: \(channel.name, privacy: .public)")
        }
        if step.alarm, let since = step.waitingSince {
            let text = ReleaseQueueWatch.alarmText(
                project: channel.name, waiting: step.waiting, since: since, now: now,
            )
            await orchestration?.noteInChat(text, visible: true)
            CockpitOrchestrationLog.logger.notice("release queue alarm: \(channel.name, privacy: .public)")
        }
    }

    /// The bound project lead gets the event through the worker-link queue and is woken when asleep.
    private func wakeReleaseLead(_ project: ProjectID, text: String) -> Bool {
        guard let binding = orchestration?.projectLead(for: project), let lead = projectLeadSession(binding) else {
            return false
        }
        CockpitWorkerLinks.shared.queue(text, for: lead.id, sender: .cockpit)
        wakeSleepingTargetForDelivery(lead.id)
        return true
    }
}
