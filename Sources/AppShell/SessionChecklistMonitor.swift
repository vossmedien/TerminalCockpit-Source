import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation

/// Each running session's own task list, read with the Claude activity pass. Claude removes its
/// task files some seconds after the last task is done, so a list that vanishes whole is kept
/// here as finished ("7/7 erledigt") instead of turning into "keine Liste".
@MainActor
@Observable
final class SessionChecklistMonitor {
    static let shared = SessionChecklistMonitor()

    private(set) var lists: [SessionID: SessionChecklist] = [:]
    /// Lists seen open and then done since the last `takeFinished()`; one already done when first
    /// seen (after a restart, say) was finished before and is not in here.
    private var finished: [SessionID: SessionChecklist] = [:]

    func takeFinished() -> [SessionID: SessionChecklist] {
        defer { finished = [:] }
        return finished
    }

    func refreshClaude(_ targets: [ClaudeActivityMonitor.Target], now: Date = Date()) async {
        let reads = await Task.detached(priority: .utility) {
            targets.map { target in
                (target.sessionID, ClaudeTaskList.read(
                    sessionID: target.transcriptID, configurationDirectory: target.configurationDirectory,
                ))
            }
        }.value
        // Plans mirrored from other CLIs are refreshed by their own pass.
        var next = lists.filter { $0.value.provider != .claude }
        for (sessionID, read) in reads {
            next[sessionID] = Self.merge(
                previous: lists[sessionID], read: read.map { Self.checklist($0.tasks, changedAt: $0.changedAt) },
                now: now,
            )
        }
        replace(with: next)
    }

    /// The plans of the running Codex and DeepSeek sessions; a session without one has none.
    func mirrorPlans(_ plans: [SessionID: SessionChecklist]) {
        var next = lists.filter { $0.value.provider == .claude }
        next.merge(plans) { _, plan in plan }
        replace(with: next)
    }

    private func replace(with next: [SessionID: SessionChecklist]) {
        guard next != lists else { return }
        finished.merge(Self.newlyFinished(previous: lists, next: next)) { _, list in list }
        lists = next
    }

    nonisolated static func newlyFinished(
        previous: [SessionID: SessionChecklist], next: [SessionID: SessionChecklist],
    ) -> [SessionID: SessionChecklist] {
        next.filter { id, list in list.isComplete && previous[id].map { !$0.isComplete } == true }
    }

    /// A list on disk is the truth. Gone from disk, a list is finished: Claude removes the files
    /// together only once every task is done, while a single deleted task leaves the others.
    nonisolated static func merge(
        previous: SessionChecklist?, read: SessionChecklist?, now: Date,
    ) -> SessionChecklist? {
        if let read {
            return read
        }
        guard var finished = previous, !finished.items.isEmpty else { return nil }
        if finished.completedAt == nil {
            finished = SessionChecklist(
                provider: finished.provider,
                items: finished.items.map {
                    .init(
                        id: $0.id,
                        title: $0.title,
                        activeTitle: $0.activeTitle,
                        state: .done,
                        blockedBy: $0.blockedBy,
                    )
                },
                changedAt: finished.changedAt, completedAt: now,
            )
        }
        return finished
    }

    nonisolated static func checklist(_ tasks: [ClaudeTask], changedAt: Date) -> SessionChecklist {
        SessionChecklist(
            provider: "claude",
            items: tasks.map { task in
                let state: SessionChecklist.State = switch task.status {
                case .pending: .pending
                case .inProgress: .active
                case .completed: .done
                }
                return .init(
                    id: task.id, title: task.subject, activeTitle: task.activeForm, state: state,
                    blockedBy: task.blockedBy,
                )
            },
            changedAt: changedAt,
        )
    }
}
