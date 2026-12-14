import Foundation

/// `cockpit_sessions` as data, only on request (`structured: true`): Codex hands a model the
/// structured JSON instead of the text, so a default would hide "du", folders and warnings from its
/// tiles. The rows are the text's page in its order; folder, process, capability hash and prior
/// bindings stay out. `freshness` is the source of the text's warning line.
public struct SessionInsightListing: Encodable, Equatable, Sendable {
    public struct Row: Encodable, Equatable, Sendable {
        public let id, name: String
        public let role: String?
        public let projectID, project, status: String
        public let goal, accountID, threadID, leadBindingID, workerDelegationID, agentMode: String?

        enum CodingKeys: String, CodingKey {
            case id, name, role, project, status, goal
            case projectID = "project_id", accountID = "account_id", threadID = "thread_id"
            case leadBindingID = "lead_binding_id", workerDelegationID = "worker_delegation_id"
            case agentMode = "agent_mode"
        }

        init(_ entry: SessionInsightEntry) {
            id = entry.id; name = entry.name; role = entry.role
            projectID = entry.projectID; project = entry.project; status = entry.status; goal = entry.goal
            accountID = entry.accountID; threadID = entry.nativeThreadID
            leadBindingID = entry.projectLeadBindingID; workerDelegationID = entry.workerDelegationID
            agentMode = entry.agentMode
        }
    }

    public let writtenAt: Date
    /// `current`, `aging` (the app runs but has not written lately) or `app_gone`.
    public let freshness: String
    public let sessions: [Row]

    enum CodingKeys: String, CodingKey {
        case writtenAt = "written_at", freshness, sessions
    }
}

public extension SessionInsightReport {
    var listingData: SessionInsightListing {
        let state = switch freshness {
        case .current: "current"
        case .aging: "aging"
        case .appGone: "app_gone"
        }
        return SessionInsightListing(
            writtenAt: snapshot.writtenAt, freshness: state, sessions: shown.map(SessionInsightListing.Row.init),
        )
    }
}
