import CockpitInboxFeature
import CoreDomain
import Darwin
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

/// The place each lead worker got in this app run (`WorkerPlacement`, TerminalCockpit #104). The brief
/// names it with its reason; a taken-over worktree is the predecessor's and is never released by a failed
/// start of its successor.
@MainActor
enum CockpitWorkerPlacements {
    private(set) static var decisions: [String: WorkerPlacement.Decision] = [:]
    /// The project's main checkout folder name per delegation: the shared caches are keyed by it.
    private static var projects: [String: String] = [:]
    /// Taken-over worktrees and the follow-up holding each between decision and tile: no second follow-up
    /// takes the same one over, and retirement leaves it alone. Once the successor has a link its tile
    /// owns the worktree; a start that never got one gives it back after `reservationLimit`.
    private static var reservations: [String: (delegation: String, at: Date)] = [:]
    static let reservationLimit: TimeInterval = 15 * 60
    /// Lead workers placed but not yet linked to a tile, per project: between the decision and the journal
    /// claim no writer claim names them, yet they write (#176). A link, a failed start or `reservationLimit`
    /// ends the entry; from its link on the worker counts as a live writer claim.
    private static var unlinked: [String: (project: ProjectID, at: Date)] = [:]

    /// Placed lead workers of `project` other than `delegation` that have no tile link yet. Ends the entries of
    /// this project that got a link or outlived the limit; a queued start's journal claim counts on its own.
    static func unlinkedPlacements(
        in project: ProjectID, except delegation: String, now: Date = .now,
    ) -> Set<String> {
        let linked = Set(CockpitWorkerLinks.shared.links.values.map(\.delegationID))
        unlinked = unlinked.filter { entry in
            entry.value.project != project
                || !linked.contains(entry.key) && now.timeIntervalSince(entry.value.at) < reservationLimit
        }
        return Set(unlinked.filter { $0.key != delegation && $0.value.project == project }.keys)
    }

    /// Every other writer the main checkout is refused for (#176): linked and journal claims, bare or as their
    /// launch intent, placed lead workers without a link, and the live tiles in the main checkout; each delegation
    /// once. The lead never counts.
    static func parallelWriters(
        _ claims: [WorkerAdmission.Running], unlinked: Set<String>, occupants: Set<String> = [],
        except delegation: String,
    ) -> Int {
        let prefix = "worker-handoff:"
        let claimed = claims.map(\.delegationID).map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }
        return Set(claimed).union(unlinked).union(occupants).subtracting([delegation]).count
    }

    static func reservation(of worktree: String, except delegation: String? = nil, now: Date = .now) -> String? {
        let path = URL(fileURLWithPath: worktree).standardizedFileURL.path
        guard let held = reservations[path], held.delegation != delegation else { return nil }
        let linked = CockpitWorkerLinks.shared.links.values.contains { $0.delegationID == held.delegation }
        guard !linked, now.timeIntervalSince(held.at) < reservationLimit else {
            reservations[path] = nil
            return nil
        }
        return held.delegation
    }

    /// A start that never got its worker gives the taken-over worktree and its parallel-writer place back.
    static func release(_ delegation: String) {
        reservations = reservations.filter { $0.value.delegation != delegation }
        unlinked[delegation] = nil
        releaseMacLeadDelegation(delegation)
    }

    /// Delegations a successor replaced in this app run (TC#243): placed again, they take no writer place and
    /// hold no worktree; their receipt's `supersededBy` is the durable record.
    private static var retired: Set<String> = []

    static func retire(_ delegation: String) {
        release(delegation)
        retired.insert(delegation)
    }

    static func isRetired(_ delegation: String) -> Bool {
        retired.contains(delegation)
    }

    static func record(
        _ decision: WorkerPlacement.Decision, delegation: String, project: String, projectID: ProjectID,
        now: Date = .now,
    ) {
        decisions[delegation] = decision
        projects[delegation] = project
        if !retired.contains(delegation) {
            unlinked[delegation] = (projectID, now)
        }
        if !retired.contains(delegation), case let .predecessorWorktree(directory, _, _) = decision.place {
            reservations[URL(fileURLWithPath: directory).standardizedFileURL.path] = (delegation, .now)
        }
        let place = switch decision.place {
        case let .predecessorWorktree(_, _, predecessor): "predecessor \(predecessor) worktree"
        case .mainCheckout: "main checkout"
        case .newWorktree: "new worktree"
        }
        // Kind and reason only: the reason names no paths or file names (`WorkerPlacement`).
        let line = "placement: \(place) – \(decision.reason)"
        CockpitOrchestrationLog.logger.notice("delegation \(delegation, privacy: .public) \(line, privacy: .public)")
    }

    static func inMainCheckout(_ delegation: String) -> Bool {
        if case .mainCheckout = decisions[delegation]?.place {
            return true
        }
        return false
    }

    static func tookOver(_ delegation: String) -> Bool {
        if case .predecessorWorktree = decisions[delegation]?.place {
            return true
        }
        return false
    }

    /// The brief's lines: the place and its reason, path-limited commits in the main checkout, shared caches.
    static func briefLines(_ delegation: String) -> [String] {
        guard let decision = decisions[delegation], let project = projects[delegation] else { return [] }
        var lines = ["Arbeitsort vom Cockpit gewählt: \(decision.reason)"]
        switch decision.place {
        case let .predecessorWorktree(directory, branch, predecessor):
            lines.append(
                "Du setzt die Arbeit von \(predecessor) im bestehenden Worktree \(directory) auf Branch \(branch) "
                    + "fort; vorhandene Commits und Änderungen dort stammen vom Vorgänger. Committe dort.",
            )
        case let .mainCheckout(directory, branch):
            lines.append(
                "Du arbeitest ohne eigenen Worktree im Haupt-Checkout \(directory) auf Branch \(branch). Committe "
                    + "nur pfadbegrenzt deine eigenen Dateien (git commit -- <deine Pfade>), nie git add -A, "
                    + "keinen Fremd-Commit, keinen Branchwechsel, kein Stash, Rebase oder Reset; fremde "
                    + "Änderungen im Checkout bleiben unberührt.",
            )
        case .newWorktree:
            break
        }
        lines.append(SharedBuildCaches.briefLine(project: project))
        return lines
    }
}

extension CockpitRootView {
    /// Gathers the facts off the main thread where Git or the process table is read, then decides.
    func placeLeadWorker(
        _ action: OrchestratorAction, project: PersistedProject, delegation: String, parent: SessionID,
        executor: any GitCommandExecuting,
    ) async -> (decision: WorkerPlacement.Decision, base: GitMainCheckoutBase) {
        let root = URL(fileURLWithPath: project.canonicalPath).standardizedFileURL
        var predecessor = await predecessorFacts(action.continues, project: project, executor: executor)
        // TC#243: a predecessor another delegation already replaced keeps its worktree for that successor.
        if let id = action.continues, predecessor != nil,
           let held = await Task.detached(priority: .utility, operation: {
               DelegationInbox.standard.externalReceipt(id: id)
           }).value.flatMap({ CockpitDelegationSupersede.heldBySuccessor($0, placing: delegation) }) {
            predecessor?.heldBy = held
        }
        let base = await GitParallelWork.mainCheckoutBase(repository: root, executor: executor)
        let main = await Self.mainCheckoutFacts(root, base: base, executor: executor)
        let owned = action.contract?.ownedFiles ?? []
        let inProject = await Task.detached(priority: .utility) { WorkerPlacement.projectPaths(owned, root: root) }
            .value
        // After the last suspension: checked and reserved in this one main-actor turn (`record`).
        if let directory = predecessor?.directory {
            if CockpitWorktreeRemovalFence.blocks(directory) {
                predecessor?.heldBy = "der laufenden Worktree-Entfernung"
            } else if let holder = CockpitWorkerPlacements.reservation(of: directory, except: delegation) {
                predecessor?.heldBy = "dem Folgeauftrag \(holder)"
            }
        }
        let parallel = parallelWriterCount(project: project, root: root, parent: parent, delegation: delegation)
        let decision = WorkerPlacement.decide(
            taskClass: action.taskClass, ownedFiles: owned, predecessor: predecessor,
            mainCheckout: main, parallelWriters: parallel, isOwnedPath: { inProject.contains($0) },
        )
        CockpitWorkerPlacements.record(
            decision, delegation: delegation, project: root.lastPathComponent, projectID: project.id,
        )
        return (decision, base)
    }

    /// The place a delegation for a session starts in: an existing checkout, or the commit a new worktree
    /// branches from (the newest default-branch tip, never a foreign branch in the main checkout). Nil for
    /// other starts and for autonomous work drafts, which keep their own worktree rule.
    func placedDelegatedWorker(
        _ action: OrchestratorAction, parent: WorkspaceSession?, project: PersistedProject, base: String, id: String,
        executor: any GitCommandExecuting = CockpitGitWorkspace.executor,
    ) async -> (existing: (directory: String, branch: String?)?, base: GitMainCheckoutBase?)? {
        guard let parent, action.handoffID == id, action.workDraft == nil, base == project.canonicalPath
        else { return nil }
        // TC#243: the delegation this one replaces ends first; its stopped tile frees the worktree it continues.
        await supersedePredecessors(of: id, continues: action.continues, parent: parent.id)
        let placed = await placeLeadWorker(
            action, project: project, delegation: id, parent: parent.id, executor: executor,
        )
        let localLead = !CockpitRemoteWorkers.isRecorded(parent.id)
        if localLead {
            let dir: String? = switch placed.decision.place {
            case let .predecessorWorktree(directory, _, _), let .mainCheckout(directory, _): directory
            case .newWorktree: nil
            }
            CockpitWorkerPlacements.noteMacLeadPlacement(
                delegation: id, directory: dir, inMainCheckout: CockpitWorkerPlacements.inMainCheckout(id),
            )
        }
        return switch placed.decision.place {
        case let .predecessorWorktree(directory, branch, _): ((directory, branch), nil)
        case let .mainCheckout(directory, _): ((directory, nil), nil)
        case .newWorktree: (nil, placed.base)
        }
    }

    /// Other writers of the main checkout for this delegation: live claims, journal claims, unlinked placements and
    /// the live tiles in the checkout (#176, #194).
    private func parallelWriterCount(
        project: PersistedProject, root: URL, parent: SessionID, delegation: String,
    ) -> Int {
        // Journal claims too: a start queued for host resources has its claim long before its link.
        let records = NativeInstructionJournal.shared.records
        return CockpitWorkerPlacements.parallelWriters(
            Self.autonomousWriters(
                live: liveWriterClaims(in: project.id),
                launches: Self.journalWriterClaims(records.values, project: project.id.rawValue, excluding: ""),
                launchParent: { records[$0]?.receipt.launchPlan?.parentSessionID }, parent: parent,
                excluding: "worker-handoff:" + delegation, ended: { launchClaimEnded($0) },
            ),
            unlinked: CockpitWorkerPlacements.unlinkedPlacements(in: project.id, except: delegation),
            occupants: CockpitWorkerPlacements.mainCheckoutOccupants(
                workspaceSessions, root: root, parent: parent, live: { isLive($0) },
                delegation: { CockpitWorkerLinks.shared.links[$0]?.delegationID },
            ),
            except: delegation,
        )
    }

    private func predecessorFacts(
        _ id: String?, project: PersistedProject, executor: any GitCommandExecuting,
    ) async -> WorkerPlacement.Predecessor? {
        guard let id else { return nil }
        guard let (tile, link) = CockpitWorkerLinks.shared.links
            .filter({ $0.value.delegationID == id && $0.value.projectID == project.id })
            .max(by: {
                ($0.value.reported ? 1 : 0, $0.value.startedAt) < ($1.value.reported ? 1 : 0, $1.value.startedAt)
            })
        else { return .init(delegationID: id, directory: nil, branch: nil, reported: false, known: false) }
        var facts = WorkerPlacement.Predecessor(
            delegationID: id, directory: link.worktree, branch: link.branch, reported: link.reported,
        )
        guard let worktree = link.worktree, let branch = link.branch, await GitWorktrees.exists(worktree)
        else { return facts }
        facts.exists = true
        let checkout = try? await GitWorkspaceService(executor: executor).inspect(URL(fileURLWithPath: worktree))
        facts.onBranch = checkout?.branch == branch
            && checkout?.directory.standardizedFileURL == URL(fileURLWithPath: worktree).standardizedFileURL
        // Unsaved changes are the predecessor's only while no other worker ever had this worktree.
        let dirty = checkout.map { (try? GitWorkspaceParsing.statusPaths($0.status))?.isEmpty != true } ?? true
        facts.foreignChanges = dirty && CockpitWorkerLinks.shared.links.contains { key, other in
            key != tile && other.worktree.map { Self.isInside($0, worktree) && Self.isInside(worktree, $0) } == true
        }
        // Read after the suspensions above, in the same main-actor turn as the decision's caller resumes.
        let inside = { (path: String) in Self.isInside(path, worktree) }
        facts.otherSessions = workspaceSessions.count { session in
            session.id != tile && inside(session.path) && (workspaceTiles.isVisible(session.id) || isLive(session.id))
        }
        if CockpitWorktreeRemovalFence.blocks(worktree) {
            facts.heldBy = "der laufenden Worktree-Entfernung"
        } else if isLive(tile) {
            facts.heldBy = "der laufenden Vorgänger-Session"
        } else {
            facts.heldBy = await Task.detached(priority: .utility) { Self.processHolding(worktree) }.value
        }
        return facts
    }

    private func isLive(_ session: SessionID) -> Bool {
        [.starting, .running, .stopping].contains(runtimeStore.runtime(for: session)?.activity)
            || CockpitSessionReopenControl.openingTargets[session] != nil
    }

    nonisolated static func isInside(_ path: String, _ folder: String) -> Bool {
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        let folder = URL(fileURLWithPath: folder).standardizedFileURL.path
        return path == folder || path.hasPrefix(folder + "/")
    }
}
