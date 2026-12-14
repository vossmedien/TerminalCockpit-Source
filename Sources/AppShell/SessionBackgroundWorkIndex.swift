import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature

extension SessionBackgroundWork {
    /// A Claude session's tasks, plus one item for work only its footer counts (plugin or Artifact
    /// comment monitors). The footer adds, it never takes anything away.
    init(claude tasks: [ClaudeBackgroundTask], footer: ClaudeFooterWork?, capturedAt: Date = Date()) {
        var items = tasks.map(Item.init(claude:))
        let named = items.count { $0.isRunning && $0.parentID == nil }
        if let footer, footer.count > named {
            items.append(.init(id: "footer", kind: .external, label: footer.label))
        }
        self.init(items: items, capturedAt: capturedAt)
    }

    /// A Codex session's native children as the orchestration last saw them.
    init(codex summary: SessionSubagentSummary) {
        self.init(
            items: summary.items.map(Item.init(child:)), capturedAt: summary.capturedAt,
            isStale: !summary.isFresh, hasMore: summary.hasMore,
        )
    }

    /// The items without their newest event: what changes only when work starts, ends or is named.
    /// Headers, strips and the sidebar redraw for this, not for each event of a monitor.
    var withoutEvents: Self {
        var work = self
        work.items = items.map { item in
            var item = item
            item.lastEvent = nil
            item.lastEventAt = nil
            return item
        }
        return work
    }
}

extension SessionBackgroundWork.Item {
    init(claude task: ClaudeBackgroundTask) {
        self.init(
            id: task.id, kind: Self.kind(of: task.kind), label: task.label ?? task.id, startedAt: task.startedAt,
            lastEventAt: task.lastEventAt ?? task.endedAt, lastEvent: task.lastEvent,
            state: Self.state(of: task.state), parentID: task.parentID, transcript: task.transcript,
            output: task.output, role: task.role, model: task.model, command: task.command,
        )
    }

    init(child: OrchestrationSubagentSnapshot) {
        self.init(
            id: child.threadID, kind: .subagent, label: child.displayTitle, lastEventAt: child.updatedAt,
            lastEvent: child.preview, state: Self.state(of: child), role: child.role, model: child.model,
        )
    }

    /// A native child that idles waits for its next task; it has not ended.
    private static func state(of child: OrchestrationSubagentSnapshot) -> SessionBackgroundWork.State {
        switch child.status {
        case "active": .running
        case "idle": .idle
        case "systemError": .failed
        default: .unknown
        }
    }

    /// The orchestration's full snapshot of a native child where it has one (model, effort), else
    /// one made from the item; the item's newest event wins.
    func snapshot(
        in summaries: [SessionID: SessionSubagentSummary], sessionID: SessionID,
    ) -> OrchestrationSubagentSnapshot {
        snapshot(summary: summaries[sessionID])
    }

    /// The same from the session's own row (`SessionSubagentLookup`).
    @MainActor func snapshot(
        in summaries: SessionSubagentLookup,
        sessionID: SessionID,
    ) -> OrchestrationSubagentSnapshot {
        snapshot(summary: summaries[sessionID])
    }

    private func snapshot(summary: SessionSubagentSummary?) -> OrchestrationSubagentSnapshot {
        guard let native = summary?.items.first(where: { $0.threadID == id }) else {
            return .init(item: self)
        }
        return .init(
            threadID: id, status: native.status, name: native.name, preview: lastEvent ?? native.preview,
            model: native.model, reasoningEffort: native.reasoningEffort,
            updatedAt: lastEventAt ?? native.updatedAt, nickname: native.nickname, role: native.role,
        )
    }

    private static func kind(of kind: ClaudeBackgroundTask.Kind) -> SessionBackgroundWork.Kind {
        switch kind {
        case .shell: .shell
        case .monitor: .monitor
        case .agent: .subagent
        case .workflow: .workflow
        }
    }

    private static func state(of state: ClaudeBackgroundTask.State) -> SessionBackgroundWork.State {
        switch state {
        case .running: .running
        case .completed: .finished
        case .failed: .failed
        case .stopped: .stopped
        case .expired: .expired
        }
    }
}

extension OrchestrationSubagentSnapshot {
    /// A background item where the Cockpit lists native subagents: chips, cards, the viewer.
    init(item: SessionBackgroundWork.Item) {
        let status = switch item.state {
        case .running: "active"
        case .failed: "systemError"
        case .unknown: "unknown"
        default: "idle"
        }
        self.init(
            threadID: item.id, status: status, name: item.label, preview: item.lastEvent, model: item.model,
            reasoningEffort: nil, updatedAt: item.lastEventAt ?? item.startedAt, role: item.role,
        )
    }
}

extension SessionSubagentSummary {
    /// The same last eligible task as the full index, without intermediate arrays or a dictionary.
    /// Array order wins, not freshness or observation time; an empty verified catalog still wins.
    static func latest(for sessionID: SessionID, in tasks: [OrchestrationTask]) -> Self? {
        guard let task = tasks.reversed().first(where: {
            !$0.isArchived && $0.responsibleSession?.sessionID == sessionID && $0.snapshot.subagents != nil
        }), let collection = task.snapshot.subagents else { return nil }
        return .init(
            sessionID: sessionID, items: collection.items, hasMore: collection.hasMore,
            isFresh: task.snapshot.isFresh, capturedAt: task.snapshot.capturedAt,
        )
    }
}

extension OrchestrationController {
    func subagentSummary(for sessionID: SessionID) -> SessionSubagentSummary? {
        SessionSubagentSummary.latest(for: sessionID, in: state.tasks)
    }
}

extension CockpitRootView {
    /// Everything a session runs besides its turn: Claude's from its transcript, Codex's children
    /// from the orchestration. `nil` for a Claude session whose transcript was not read to its end.
    func backgroundWork(for sessionID: SessionID) -> SessionBackgroundWork? {
        let claude = ClaudeActivityMonitor.shared.work[sessionID]
        let codex = orchestration?.subagentSummary(for: sessionID).map(SessionBackgroundWork.init(codex:))
        guard let claude else { return codex }
        return codex.map(claude.merging) ?? claude
    }

    var sessionBackgroundWork: [SessionID: SessionBackgroundWork] {
        let codex = (orchestration?.sessionSubagentIndex ?? [:]).mapValues(SessionBackgroundWork.init(codex:))
        return codex.merging(ClaudeActivityMonitor.shared.work) { codex, claude in claude.merging(codex) }
    }

    /// Native subagents of every session, Claude's included, for chips, cards and the Jev view.
    var sessionSubagentIndex: [SessionID: SessionSubagentSummary] {
        var index = orchestration?.sessionSubagentIndex ?? [:]
        for (sessionID, work) in ClaudeActivityMonitor.shared.work {
            let children = work.items.filter(\.isAgent).map(OrchestrationSubagentSnapshot.init(item:))
            guard !children.isEmpty else { continue }
            let known = index[sessionID]
            index[sessionID] = .init(
                sessionID: sessionID, items: (known?.items ?? []) + children, hasMore: known?.hasMore ?? false,
                isFresh: known?.isFresh ?? true, capturedAt: known?.capturedAt ?? work.capturedAt,
            )
        }
        return index
    }
}
