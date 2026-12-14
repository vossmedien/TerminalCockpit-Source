import Foundation
import PersistenceAPI
import ProjectFeature
import ReleaseChannelFeature

/// Pace and memory of the worktree retirement. A delivered candidate (release channel `complete`) is
/// handled at the next minute; every registered project is reconciled every 30 minutes. Nothing runs in
/// the first ten minutes after launch, while tiles re-attach, nor under the launch hold (AC-S5).
@MainActor
enum CockpitWorktreeRetirementState {
    static let fullInterval: TimeInterval = 30 * 60
    static let launchGrace: TimeInterval = 10 * 60
    static let deliveredKey = "cockpit.worktree-retirement.delivered"
    static let askedKey = "cockpit.worktree-retirement.asked"
    static let memoryLimit = 2000

    static var firstSlotAt: Date?
    static var lastFullPass: Date?
    /// Failed inventories per delivery; after `deliveryAttempts` the 30-minute pass takes over.
    static var failedDeliveries: [String: Int] = [:]
    static let deliveryAttempts = 3

    static func remembered(_ key: String) -> Set<String> {
        Set(UserDefaults.cockpit.stringArray(forKey: key) ?? [])
    }

    static func remember(_ values: [String], in key: String) {
        guard !values.isEmpty else { return }
        let current = UserDefaults.cockpit.stringArray(forKey: key) ?? []
        UserDefaults.cockpit.set(Array((current + values).suffix(memoryLimit)), forKey: key)
    }
}

/// Read once per slot for every project of the pass.
struct CockpitWorktreeRetirementPass: Sendable {
    /// Normalized process working directories; nil when `lsof` did not answer.
    var workingDirectories: Set<String>?
    /// Every registered project's checkout, normalized.
    var canonical: Set<String>
}

/// What one project pass decided; the log line and the lead's question come from it.
struct CockpitWorktreeRetirementResult: Equatable {
    var removedWorktrees: [String] = []
    var removedBranches: [String] = []
    var kept: [String: String] = [:]
    var questions: [(branch: String, tip: String, place: String, what: String)] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.removedWorktrees == rhs.removedWorktrees && lhs.removedBranches == rhs.removedBranches
            && lhs.kept == rhs.kept && lhs.questions.map(\.branch) == rhs.questions.map(\.branch)
    }
}

extension CockpitRootView {
    /// The minute slot: keep worker `gh` access current, then retire what deliveries and ended workers left.
    func runWorktreeRetirementSlot(now: Date = Date()) async {
        await syncWorkerGitHubAccess(now: now)
        guard !recoveryDecisionGate.holdsAutomaticWork else { return }
        let first = CockpitWorktreeRetirementState.firstSlotAt ?? now
        CockpitWorktreeRetirementState.firstSlotAt = first
        guard now.timeIntervalSince(first) >= CockpitWorktreeRetirementState.launchGrace else { return }
        let projects = projectController.listedProjects
        let deliveries = await newDeliveries(projects)
        let last = CockpitWorktreeRetirementState.lastFullPass
        let fullPass = last.map { now.timeIntervalSince($0) >= CockpitWorktreeRetirementState.fullInterval } ?? true
        guard !deliveries.isEmpty || fullPass else { return }
        // One lsof reading and one set of registered checkouts for the whole pass.
        let pass = await CockpitWorktreeRetirementPass(
            workingDirectories: CockpitWorktreeRetirementFiles.processWorkingDirectories(),
            canonical: Set(projects.map { CockpitWorktreeRetirementPlan.standardized($0.canonicalPath) }),
        )
        for (project, key, delivery) in deliveries {
            let failures = await retireWorktrees(of: project, delivery: delivery, pass: pass)
                ? 0 : CockpitWorktreeRetirementState.failedDeliveries[key, default: 0] + 1
            CockpitWorktreeRetirementState.failedDeliveries[key] = failures
            guard failures == 0 || failures >= CockpitWorktreeRetirementState.deliveryAttempts else { continue }
            CockpitWorktreeRetirementState.failedDeliveries[key] = nil
            CockpitWorktreeRetirementState.remember([key], in: CockpitWorktreeRetirementState.deliveredKey)
        }
        guard fullPass else { return }
        CockpitWorktreeRetirementState.lastFullPass = now
        for project in projects {
            await retireWorktrees(of: project, delivery: nil, pass: pass)
        }
    }

    /// Delivered candidates not handled yet: project, memory key, delivered revision and its base.
    private func newDeliveries(_ projects: [PersistedProject])
        async -> [(PersistedProject, String, CockpitWorktreeRetirementGit.Delivery)] {
        let handled = CockpitWorktreeRetirementState.remembered(CockpitWorktreeRetirementState.deliveredKey)
        let paths = projects.map(\.canonicalPath)
        let found = await Task.detached(priority: .utility) {
            () -> [Int: (String, CockpitWorktreeRetirementGit.Delivery)] in
            var result: [Int: (String, CockpitWorktreeRetirementGit.Delivery)] = [:]
            for (index, path) in paths.enumerated() {
                guard let store = try? ReleaseChannelStore.locate(URL(fileURLWithPath: path, isDirectory: true)),
                      store.exists, let candidate = try? store.read().candidate, candidate.phase == .delivered,
                      let revision = candidate.deliveredRevision ?? candidate.build?.builtHead else { continue }
                let delivery = CockpitWorktreeRetirementGit.Delivery(revision: revision, base: candidate.baseCommit)
                result[index] = (path + "|" + candidate.id, delivery)
            }
            return result
        }.value
        return found.sorted { $0.key < $1.key }.compactMap { index, value in
            handled.contains(value.0) ? nil : (projects[index], value.0, value.1)
        }
    }

    /// One project: inventory, verdicts, native removals, one question for the lead. False when the
    /// inventory could not be read, so a delivery is tried again at the next slot.
    @discardableResult
    func retireWorktrees(
        of project: PersistedProject, delivery: CockpitWorktreeRetirementGit.Delivery?,
        pass: CockpitWorktreeRetirementPass,
    ) async -> Bool {
        let git = CockpitWorktreeRetirementGit(executor: CockpitGitWorkspace.executor)
        let repository = URL(fileURLWithPath: project.canonicalPath, isDirectory: true)
        let release = await Task.detached(priority: .utility) { Self.releaseBranches(repository) }.value
        guard let inventory = try? await git.inventory(repository, delivery: delivery, release: release)
        else { return false }
        var result = CockpitWorktreeRetirementResult()
        let guards = await worktreeRetirementGuards(
            project, workingDirectories: pass.workingDirectories, canonical: pass.canonical,
        )
        await retireListedWorktrees(inventory, guards: guards, git: git, result: &result)
        await retireLooseBranches(inventory, enqueued: guards.enqueued, git: git, result: &result)
        if !result.removedWorktrees.isEmpty || !result.removedBranches.isEmpty {
            let (name, trees, branches) = (project.name, result.removedWorktrees.count, result.removedBranches.count)
            CockpitOrchestrationLog.logger.notice(
                "worktree retirement \(name, privacy: .public): \(trees) worktrees, \(branches) branches removed",
            )
        }
        for (path, reason) in result.kept where reason.hasPrefix("Git:") {
            CockpitOrchestrationLog.logger
                .notice("worktree kept \(path, privacy: .public): \(reason, privacy: .public)")
        }
        await askLeadAboutUnintegratedWork(project, inventory: inventory, result.questions)
        return true
    }

    /// The project's release channel candidate branches; nil without a readable channel, then none of
    /// them is touched. The current candidate stays until it is delivered or rejected.
    nonisolated static func releaseBranches(_ repository: URL) -> CockpitWorktreeRetirementGit.ReleaseBranches? {
        guard let store = try? ReleaseChannelStore.locate(repository), store.exists,
              let state = try? store.read(),
              let configuration = try? ReleaseChannelConfiguration.load(projectRoot: repository),
              let prefix = CockpitWorktreeRetirementPlan.releasePrefix(configuration.candidateBranchPrefix)
        else { return nil }
        let open = state.candidate.flatMap { [.delivered, .rejected].contains($0.phase) ? nil : $0.branch }
        return .init(prefix: prefix, open: open)
    }
}
