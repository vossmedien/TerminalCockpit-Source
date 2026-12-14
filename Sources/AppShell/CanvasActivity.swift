import CockpitInboxFeature
import CoreDomain
import Foundation

/// Something that happened between two nodes: the orchestrator acting on a session, a delegation
/// moving on, two sessions meeting in the same files. Drives the timeline and the edge pulses.
struct CanvasEvent: Equatable, Identifiable, Sendable {
    enum Kind: String, Sendable {
        case assessment
        case followup
        case answer
        case userReply
        case completion
        case quotaPause
        case subagentRequest
        case cockpitNote
        case delegationRequested
        case delegationStarted
        case delegationReported
        case overlap
    }

    let id: String
    let date: Date
    let kind: Kind
    let from: CanvasNodeID
    let to: CanvasNodeID?
    let text: String
}

/// A decision of the orchestrator as the canvas needs it.
struct CanvasDecision: Equatable, Sendable {
    let id: UUID
    let session: SessionID
    let kind: OrchestrationActionKind?
    let date: Date
    let summary: String
}

/// The recent events, newest first, from the Cockpit's existing records.
enum CanvasEventBuilder {
    static let window: TimeInterval = 30 * 60
    static let limit = 40

    static func events(
        decisions: [CanvasDecision], notes: [(id: UUID, date: Date, text: String)],
        links: [SessionID: WorkerLink], approvals: [PendingDelegation], overlaps: [CanvasOverlap],
        overlapSeen: [String: Date], titles: [SessionID: String], now: Date,
    ) -> [CanvasEvent] {
        var events = decisions.map { decision in
            CanvasEvent(
                id: "d|\(decision.id)", date: decision.date, kind: kind(decision.kind), from: .orchestrator,
                to: .session(decision.session), text: decision.summary,
            )
        }
        events += notes.map {
            CanvasEvent(
                id: "n|\($0.id)",
                date: $0.date,
                kind: .cockpitNote,
                from: .orchestrator,
                to: nil,
                text: $0.text,
            )
        }
        events += delegationEvents(links, titles: titles)
        events += approvals.map {
            CanvasEvent(
                id: "a|\($0.id)", date: now, kind: .delegationRequested, from: .session($0.requester), to: nil,
                text: $0.task,
            )
        }
        events += overlaps.compactMap { overlap in
            let key = pairKey(overlap.first, overlap.second)
            guard let seen = overlapSeen[key] else { return nil }
            return CanvasEvent(
                id: "o|\(key)", date: seen, kind: .overlap, from: .session(overlap.first),
                to: .session(overlap.second),
                text: CanvasText.overlap(files: overlap.files, sharesCheckout: overlap.sharesCheckout),
            )
        }
        return events.filter { now.timeIntervalSince($0.date) <= window && $0.date <= now.addingTimeInterval(5) }
            .sorted { ($0.date, $0.id) > ($1.date, $1.id) }
        // The graph applies its display limit after project selection, never before attribution.
    }

    /// The same key `CockpitParallelWork` files its reports under.
    static func pairKey(_ first: SessionID, _ second: SessionID) -> String {
        [first, second].map(\.rawValue.uuidString).sorted().joined(separator: "|")
    }

    static func kind(_ action: OrchestrationActionKind?) -> CanvasEvent.Kind {
        switch action {
        case .followup, .peerInformation: .followup
        case .answer: .answer
        case .userReply: .userReply
        case .completion: .completion
        case .quotaPause: .quotaPause
        case .delegation: .subagentRequest
        case nil: .assessment
        }
    }

    private static func delegationEvents(
        _ links: [SessionID: WorkerLink],
        titles: [SessionID: String],
    ) -> [CanvasEvent] {
        links.flatMap { worker, link -> [CanvasEvent] in
            let name = titles[worker] ?? link.provider
            let started = CanvasEvent(
                id: "w|\(link.delegationID)", date: link.startedAt, kind: .delegationStarted,
                from: .session(link.parent), to: .session(worker), text: name,
            )
            var events = [started]
            if let reported = link.reportedAt {
                events.append(CanvasEvent(
                    id: "r|\(link.delegationID)", date: reported, kind: .delegationReported,
                    from: .session(worker), to: .session(link.parent), text: name,
                ))
            }
            return events
        }
    }
}
