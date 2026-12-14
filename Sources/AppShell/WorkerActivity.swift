import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature

/// Workers, processes and subagents in one list: the same words, counts and targets wherever the
/// activity shows. Built only from data the Cockpit already holds; nothing here reads a file.
enum WorkerActivity {
    enum Kind: Int, CaseIterable, Sendable {
        case worker
        case process
        case subagent
    }

    enum Status: Int, CaseIterable, Sendable {
        case waiting
        case blocked
        case running
        case idle
        case done
        /// Closed, stopped or failed without a result: listed as ended, never silently gone.
        case ended
        /// Last seen running in a closed tile, with no current observation: neither running nor ended.
        case unknown

        var hasEnded: Bool {
            self == .done || self == .ended
        }
    }

    enum Scope: Equatable, Sendable {
        case all
        case project(ProjectID)
        case session(SessionID)
        case workers(of: SessionID)
    }

    enum Filter: CaseIterable, Sendable {
        case current
        case running
        case waiting
        case done
        case all

        func admits(_ status: Status) -> Bool {
            switch self {
            case .current: [.running, .idle, .waiting, .blocked].contains(status)
            case .running: [.running, .idle].contains(status)
            case .waiting: [.waiting, .blocked].contains(status)
            case .done: status.hasEnded
            case .all: true
            }
        }
    }

    /// What the list needs of an open tile.
    struct SessionFacts: Equatable, Sendable {
        let id: SessionID
        let projectID: ProjectID
        let title: String
        let model: String?
        let status: SessionStatus?
        /// An open tile; a closed one keeps its project and title for its background work.
        var isOpen = true
    }

    struct Entry: Identifiable, Equatable, Sendable {
        let id: String
        let kind: Kind
        let status: Status
        let title: String
        /// One line: the worker's requester or the session a process or subagent belongs to.
        let detail: String
        let model: String?
        let startedAt: Date?
        /// The worker's own tile, or the session a process or subagent runs in.
        let sessionID: SessionID
        /// The session a worker reports to.
        let parentID: SessionID?
        let projectID: ProjectID?
        /// Opens in the viewer: a process's output or a subagent's transcript.
        let item: SessionBackgroundWork.Item?
        /// The worker reported; its report went to `parentID`.
        let hasReport: Bool
        /// The table's columns: the requesting or hosting session, and one muted line.
        var requester: String?
        var subtitle: String?
        /// A worker's open tile status, which decides whether the chip counts it as active.
        var sessionStatus: SessionStatus?
    }

    static func entries(
        sessions: [SessionFacts], links: [SessionID: WorkerLink], background: [SessionID: SessionBackgroundWork],
        roles: [SessionID: String] = [:], now: Date = Date(),
    ) -> [Entry] {
        let byID = Dictionary(sessions.map { ($0.id, $0) }) { first, _ in first }
        let workers = links.map { id, link in worker(
            id,
            link: link,
            session: byID[id],
            parent: byID[link.parent],
            role: roles[id],
        ) }
        // A main agent can wait for a native TUI choice without a delegated worker or background item.
        let waitingSessions = sessions.compactMap { session -> Entry? in
            guard session.isOpen, session.status == .waiting, links[session.id] == nil else { return nil }
            return waitingSession(session)
        }
        let work = background.flatMap { sessionID, work in
            work.items.filter { $0.parentID == nil }.map {
                item(sessionID, $0, session: byID[sessionID], isCurrent: isCurrent(work, now: now))
            }
        }
        return (workers + waitingSessions + work).sorted(by: order)
    }

    static func filtered(
        _ entries: [Entry], scope: Scope, filter: Filter = .all, query: String = "",
    ) -> [Entry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            let ownerSessionID: SessionID? = if entry.kind == .worker, let parentID = entry.parentID {
                parentID
            } else {
                entry.sessionID
            }
            let inScope = switch scope {
            case .all: true
            case let .project(id): entry.projectID == id
            case let .session(id): ownerSessionID == id
            case let .workers(parent): entry.kind == .worker && entry.parentID == parent
            }
            let matches = needle.isEmpty || entry.title.localizedCaseInsensitiveContains(needle)
                || entry.detail.localizedCaseInsensitiveContains(needle)
            return inScope && filter.admits(entry.status) && matches
        }
    }

    /// How many entries each filter shows, for its label and the summary strip.
    static func counts(_ entries: [Entry]) -> [Filter: Int] {
        Dictionary(uniqueKeysWithValues: Filter.allCases.map { filter in
            (filter, entries.count { filter.admits($0.status) })
        })
    }

    private static func worker(
        _ id: SessionID, link: WorkerLink, session: SessionFacts?, parent: SessionFacts?, role: String?,
    ) -> Entry {
        let status: Status = if let session, session.isOpen, session.status?.isBusy == true,
                                link.projectID == nil || link.projectID == session.projectID {
            .running
        } else if link.accepted == true || link.reported {
            .done
        } else if let session, session.isOpen {
            status(of: session.status)
        } else {
            .ended
        }
        let requester = parent?.title ?? String(localized: "Auftraggeber geschlossen", bundle: .main)
        return Entry(
            id: "worker:" + id.rawValue.uuidString, kind: .worker, status: status,
            title: role.flatMap { $0.isEmpty ? nil : $0 } ?? session?.title ?? link.provider,
            detail: String(localized: "Auftrag von \(requester)", bundle: .main),
            model: link.model ?? session?.model, startedAt: link.startedAt, sessionID: id, parentID: link.parent,
            projectID: link.projectID ?? session?.projectID ?? parent?.projectID, item: nil,
            hasReport: link.reported, requester: parent?.title, subtitle: link.branch,
            sessionStatus: session?.isOpen == true ? session?.status : nil,
        )
    }

    private static func waitingSession(_ session: SessionFacts) -> Entry {
        Entry(
            id: "session:" + session.id.rawValue.uuidString, kind: .worker, status: .waiting,
            title: session.title, detail: String(localized: "Wartet auf dich", bundle: .main),
            model: session.model, startedAt: nil, sessionID: session.id, parentID: nil,
            projectID: session.projectID, item: nil, hasReport: false, requester: session.title, subtitle: nil,
            sessionStatus: session.status,
        )
    }

    private static func status(of session: SessionStatus?) -> Status {
        switch session {
        case .waiting: .waiting
        case .blocked, .outOfCredit, .limited, .failed, .paused: .blocked
        case .stopped, .scopeStopped, .sleeping: .ended
        case .resourceWaiting, .resourceUnknown: .unknown
        case .ready, .done: .idle
        case .working, .subagents, .background: .running
        case .checking, .unavailable, nil: .unknown
        }
    }

    /// A look at most two minutes old that the source does not flag as outdated.
    static func isCurrent(_ work: SessionBackgroundWork, now: Date) -> Bool {
        !work.isStale && CockpitFactsClock.within(120, of: work.capturedAt, now: now)
    }

    private static func item(
        _ sessionID: SessionID, _ item: SessionBackgroundWork.Item, session: SessionFacts?, isCurrent: Bool,
    ) -> Entry {
        let closed = session?.isOpen != true
        let status: Status = switch item.state {
        // An old native catalog cannot prove that a child still runs or waits, even in an open tile.
        case .running: isCurrent ? .running : .unknown
        case .idle: isCurrent ? .idle : .unknown
        case .unknown: .unknown
        case .finished: .done
        case .failed, .stopped, .expired: .ended
        }
        return Entry(
            id: "work:\(sessionID.rawValue.uuidString):\(item.id)", kind: item.isAgent ? .subagent : .process,
            status: status, title: item.role.map { "\($0) · \(item.label)" } ?? item.label,
            detail: [session?.title, item.lastEvent].compactMap(\.self).joined(separator: " · "), model: item.model,
            startedAt: item.startedAt, sessionID: sessionID, parentID: nil, projectID: session?.projectID,
            // A workflow run has no transcript of its own; its row opens the session.
            item: item.kind == .workflow ? nil : item, hasReport: false, requester: session?.title,
            subtitle: closed ? [item.lastEvent, String(localized: "Kachel geschlossen", bundle: .main)]
                .compactMap(\.self).joined(separator: " · ") : item.lastEvent,
        )
    }

    /// Most urgent first, then the newest.
    private static func order(_ lhs: Entry, _ rhs: Entry) -> Bool {
        if lhs.status != rhs.status {
            return lhs.status.rawValue < rhs.status.rawValue
        }
        return (lhs.startedAt ?? .distantPast) > (rhs.startedAt ?? .distantPast)
    }
}

extension WorkerActivity.Entry {
    /// Active exactly when the Sessions list's default filter shows its tile; a ready, limited or failed
    /// worker is not. Counting those had the sidebar say "7 Worker" next to an empty list (TC#323).
    var isActiveWorker: Bool {
        kind == .worker && !status.hasEnded && sessionStatus.map {
            SessionActivitySelection.standard.selected.contains(SessionActivityFilter(status: $0))
        } == true
    }

    var isReadyWorker: Bool {
        kind == .worker && status == .idle && sessionStatus == .ready
    }

    /// What the chip's title, tooltip and VoiceOver name: an active or ready worker, a process or
    /// subagent still running or waiting.
    var countsOnChip: Bool {
        kind == .worker ? isActiveWorker || isReadyWorker : !status.hasEnded && status != .unknown
    }

    /// Drawn as live work: what the chip names, except ready workers.
    var isLiveOnChip: Bool {
        countsOnChip && !isReadyWorker
    }
}

extension WorkerActivity {
    /// "3 Worker · 2 bereit · 1 Prozess · 2 Subagenten" for work still running or waiting. Workers count as
    /// the Sessions list's default filter shows them (`isActiveWorker`); ready ones are named apart.
    static func chipTitle(_ entries: [Entry]) -> String? {
        let live = entries.filter(\.countsOnChip)
        let parts = Kind.allCases.flatMap { kind -> [String?] in
            guard kind == .worker else { return [kindTitle(kind, count: live.count { $0.kind == kind })] }
            let ready = live.count(where: \.isReadyWorker)
            return [
                kindTitle(.worker, count: live.count(where: \.isActiveWorker)),
                ready > 0 ? String(localized: "\(ready) bereit", bundle: .main) : nil,
            ]
        }.compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func kindTitle(_ kind: Kind, count: Int) -> String? {
        guard count > 0 else { return nil }
        switch (kind, count) {
        case (.worker, _): return String(localized: "\(count) Worker", bundle: .main)
        case (.process, 1): return String(localized: "1 Hintergrundprozess", bundle: .main)
        case (.process, _): return String(localized: "\(count) Hintergrundprozesse", bundle: .main)
        case (.subagent, 1): return String(localized: "1 Subagent", bundle: .main)
        case (.subagent, _): return String(localized: "\(count) Subagenten", bundle: .main)
        }
    }
}
