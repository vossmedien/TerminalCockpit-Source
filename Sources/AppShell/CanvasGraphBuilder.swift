import CoreDomain
import Foundation

/// Everything the canvas is drawn from, captured from the Cockpit's live state in one pass.
struct CanvasGraphInput: Equatable, Sendable {
    var sessions: [CanvasSessionInput] = []
    var workerLinks: [SessionID: WorkerLink] = [:]
    var pendingApprovals = 0
    var overlaps: [CanvasOverlap] = []
    var orchestrator: CanvasOrchestrator?
    var jev: CanvasJevProjection?
    /// nil means composition has not connected the existing mirrored inbox.
    var bubbleCandidates: [CanvasInboxBubbleCandidate]?
    /// Project folders, to name the branch of a worker's worktree.
    var projectPaths: [ProjectID: String] = [:]
    var projectTitles: [ProjectID: String] = [:]
    /// Recent events, newest first, for the timeline and the edge pulses.
    var events: [CanvasEvent] = []
}

/// Turns the live state into groups, nodes and edges. Pure, so the picture can be tested without
/// a window and redrawn cheaply whenever a source changes.
enum CanvasGraphBuilder {
    static func build(_ input: CanvasGraphInput, now _: Date = Date()) -> CanvasGraph {
        let signals = signals(input)
        let visible = input.sessions
        let visibleIDs = Set(visible.map(\.id))
        var graph = CanvasGraph()
        graph.groups = groups(visible, links: input.workerLinks)
        graph.signals = signals.filter { visibleIDs.contains($0.key) }
        graph.quiet = quiet(input.sessions, shown: visibleIDs, signals: signals)
        graph.orchestrator = input.orchestrator
        graph.jev = input.jev
        graph.hasBubbleSource = input.bubbleCandidates != nil
        graph.workers = workerCounts(input)
        graph.events = Array(input.events.prefix(CanvasEventBuilder.limit))
        graph.edges = supervisionEdges(input.orchestrator, visible: visibleIDs)
            + delegationEdges(input, visible: visibleIDs)
            + overlapEdges(input.overlaps, visible: visibleIDs)
        return graph
    }

    /// Each session's Signal state; a worker's result decides between review and done.
    static func signals(_ input: CanvasGraphInput) -> [SessionID: CanvasSignalState] {
        let present = Set(input.sessions.map(\.id))
        return Dictionary(input.sessions.map { session in
            let worker = input.workerLinks[session.id].flatMap { state(of: $0, present: present.contains(session.id)) }
            return (session.id, CanvasSignalState(session, worker: worker))
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Projects whose sessions are all filtered out, by name; they keep their counts for the dock.
    static func quiet(
        _ sessions: [CanvasSessionInput], shown: Set<SessionID>, signals: [SessionID: CanvasSignalState],
    ) -> [CanvasQuietProject] {
        let shownProjects = Set(sessions.filter { shown.contains($0.id) }.map(\.projectID))
        var projects: [ProjectID: CanvasQuietProject] = [:]
        for session in sessions where !shownProjects.contains(session.projectID) {
            var project = projects[session.projectID]
                ?? CanvasQuietProject(id: session.projectID, title: session.project)
            let state = signals[session.id] ?? .idle
            project.waiting += state.needsUser ? 1 : 0
            project.active += state == .working ? 1 : 0
            projects[session.projectID] = project
        }
        return projects.values.sorted { sortKey($0.title, $0.id.rawValue) < sortKey($1.title, $1.id.rawValue) }
    }

    /// Projects by name; inside, each session is followed by the workers it started.
    static func groups(_ sessions: [CanvasSessionInput], links: [SessionID: WorkerLink]) -> [CanvasProjectGroup] {
        let byProject = Dictionary(grouping: sessions, by: \.projectID)
        return byProject.map { projectID, members in
            CanvasProjectGroup(id: projectID, title: members[0].project, sessions: ordered(members, links: links))
        }
        .sorted { sortKey($0.title, $0.id.rawValue) < sortKey($1.title, $1.id.rawValue) }
    }

    /// Case-insensitive by title, the identifier breaking ties so the order never flickers.
    static func sortKey(_ title: String, _ id: UUID) -> String {
        title.localizedLowercase + "\u{0}" + id.uuidString
    }

    static func ordered(_ sessions: [CanvasSessionInput], links: [SessionID: WorkerLink]) -> [CanvasSessionInput] {
        let ids = Set(sessions.map(\.id))
        let sorted = sessions.sorted { sortKey($0.title, $0.id.rawValue) < sortKey($1.title, $1.id.rawValue) }
        let children = Dictionary(grouping: sorted.compactMap { session in
            links[session.id].flatMap { ids.contains($0.parent) ? ($0.parent, session) : nil }
        }, by: \.0).mapValues { $0.map(\.1) }
        var result: [CanvasSessionInput] = []
        var placed = Set<SessionID>()
        func place(_ session: CanvasSessionInput) {
            guard placed.insert(session.id).inserted else { return }
            result.append(session)
            children[session.id]?.forEach(place)
        }
        sorted.filter { session in links[session.id].map { !ids.contains($0.parent) } ?? true }.forEach(place)
        // Cycles cannot come from the Cockpit, but a hand-edited store must not hide sessions.
        sorted.forEach(place)
        return result
    }

    static func workerCounts(_ input: CanvasGraphInput) -> CanvasWorkerCounts {
        let present = Set(input.sessions.map(\.id))
        var counts = CanvasWorkerCounts(open: input.pendingApprovals)
        for (worker, link) in input.workerLinks {
            switch state(of: link, present: present.contains(worker)) {
            case .running: counts.running += 1
            case .reported: counts.reported += 1
            case .adopted: counts.adopted += 1
            case .open, nil: break
            }
        }
        return counts
    }

    /// Taken over once its branch reached the project's main line; a worker closed before it
    /// reported has no result to show.
    static func state(of link: WorkerLink, present: Bool) -> CanvasWorkerState? {
        if link.accepted == true {
            return .adopted
        }
        switch (link.reported, present) {
        case (false, true): return .running
        case (true, _): return .reported
        case (false, false): return nil
        }
    }

    /// `cockpit/<name>` for a worktree `<repository>-<name>` beside the project folder.
    static func branch(worktree: String?, projectPath: String?) -> String? {
        guard let worktree, let projectPath else { return nil }
        let name = URL(fileURLWithPath: worktree).lastPathComponent
        let prefix = URL(fileURLWithPath: projectPath).lastPathComponent + "-"
        guard name.hasPrefix(prefix), name.count > prefix.count else { return nil }
        return "cockpit/" + name.dropFirst(prefix.count)
    }

    private static func supervisionEdges(_ orchestrator: CanvasOrchestrator?, visible: Set<SessionID>) -> [CanvasEdge] {
        guard let orchestrator else { return [] }
        var seen = Set<SessionID>()
        return orchestrator.supervised.filter { visible.contains($0) && seen.insert($0).inserted }.map {
            CanvasEdge(from: .orchestrator, to: .session($0), kind: .supervision)
        }
    }

    private static func delegationEdges(_ input: CanvasGraphInput, visible: Set<SessionID>) -> [CanvasEdge] {
        let projects = Dictionary(input.sessions.map { ($0.id, $0.projectID) }, uniquingKeysWith: { first, _ in first })
        return input.workerLinks
            .filter { visible.contains($0.key) && visible.contains($0.value.parent) }
            .sorted { $0.key.rawValue.uuidString < $1.key.rawValue.uuidString }
            .compactMap { worker, link in
                guard let state = state(of: link, present: true) else { return nil }
                let path = projects[link.parent].flatMap { input.projectPaths[$0] }
                let delegation = CanvasDelegation(
                    provider: link.provider, branch: link.branch ?? branch(worktree: link.worktree, projectPath: path),
                    worktree: link.worktree.map { URL(fileURLWithPath: $0).lastPathComponent }, state: state,
                )
                return CanvasEdge(from: .session(link.parent), to: .session(worker), kind: .delegation(delegation))
            }
    }

    private static func overlapEdges(_ overlaps: [CanvasOverlap], visible: Set<SessionID>) -> [CanvasEdge] {
        overlaps.filter { visible.contains($0.first) && visible.contains($0.second) && $0.first != $0.second }.map {
            CanvasEdge(
                from: .session($0.first), to: .session($0.second),
                kind: .overlap(files: $0.files, sharesCheckout: $0.sharesCheckout),
            )
        }
    }
}
