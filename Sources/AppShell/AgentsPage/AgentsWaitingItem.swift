import CoreDomain
import Foundation
import SwiftUI

/// One thing that waits for the user on the Agents page: a session's request or a proposal to review.
enum AgentsWaitingItem: Identifiable {
    case request(CockpitQuestion)
    case proposal(OrchestrationDecision, project: String)

    var id: String {
        switch self {
        case let .request(question): "request-\(question.id)"
        case let .proposal(decision, _): "proposal-\(decision.actionID.uuidString)"
        }
    }

    var project: String {
        switch self {
        case let .request(question): question.project
        case let .proposal(_, project): project
        }
    }

    var kind: OrchestrationAttentionCard<EmptyView>.Kind {
        switch self {
        case let .request(question): .init(question.route)
        case .proposal: .proposal
        }
    }

    var date: Date? {
        switch self {
        case let .request(question): question.askedAt
        case let .proposal(decision, _): decision.createdAt
        }
    }

    /// The ask in one or two lines for the rail; the card shows the whole text.
    var preview: String {
        switch self {
        case let .request(question): question.presentedText.ask
        case let .proposal(decision, _): decision.reason
        }
    }
}

/// What the page needs from its window: the Jev history it presents and the app's settings.
struct AgentsPageHost {
    var showsJev: Binding<Bool> = .constant(false)
    var openSettings: () -> Void = {}
    var openSession: (SessionID) -> Void = { _ in }
}

extension EnvironmentValues {
    @Entry var agentsPageHost = AgentsPageHost()
}
