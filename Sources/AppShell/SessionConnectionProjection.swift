import CoreDomain
import Foundation

struct SessionConnection: Equatable, Identifiable {
    enum Relation: String { case requester, worker }
    let peerID: SessionID
    let projectID: ProjectID
    let project: String
    let session: String
    let relation: Relation
    let reported: Bool

    var id: String {
        relation.rawValue + "|" + peerID.rawValue.uuidString
    }
}

/// Exact retained workspace links, independent of the current project/filter/visible tile selection.
struct SessionConnectionProjection: Equatable {
    private var bySession: [SessionID: [SessionConnection]] = [:]

    init(sessions: [WorkspaceSession], links: [SessionID: WorkerLink]) {
        let known = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (childID, link) in links {
            // Each child has one link, so no pair can repeat; a duplicate search per link was quadratic in a
            // lead's workers on every root body (2111: `append` took 127 of its 209 main-thread samples, #356).
            guard childID != link.parent, let child = known[childID], let parent = known[link.parent] else { continue }
            append(parent, peer: child, relation: .worker, reported: link.reported)
            append(child, peer: parent, relation: .requester, reported: link.reported)
        }
        bySession = bySession.mapValues { entries in
            entries.sorted { ($0.relation.rawValue, $0.project, $0.session, $0.id)
                < ($1.relation.rawValue, $1.project, $1.session, $1.id)
            }
        }
    }

    func connections(for session: SessionID) -> [SessionConnection] {
        bySession[session] ?? []
    }

    private mutating func append(
        _ session: WorkspaceSession, peer: WorkspaceSession, relation: SessionConnection.Relation,
        reported: Bool = false,
    ) {
        let connection = SessionConnection(
            peerID: peer.id, projectID: peer.projectID, project: peer.project, session: peer.session,
            relation: relation, reported: reported,
        )
        bySession[session.id, default: []].append(connection)
    }
}
