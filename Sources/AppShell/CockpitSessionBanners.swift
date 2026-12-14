import CockpitInboxFeature
import CoreDomain
import Foundation

/// Which question each session's one banner shows (`CockpitQuestionNotifications.identifier`), which
/// question took a banner over as another read of the same situation (a reply or a button of the
/// older wording reaches the question the session asks now), and when the Cockpit last answered in
/// each session.
struct CockpitSessionBanners {
    private enum State: Equatable {
        case showing(String)
        case withdrawn
    }

    private var states: [SessionID: State] = [:]
    /// Each question whose banner another read of its situation took over, to the question it shows now.
    private var successors: [String: String] = [:]
    /// An answer or a pressed option the Cockpit sent to the session (card, banner, iPhone, YOLO).
    private var inputs: [SessionID: Date] = [:]

    /// `replacing`: the question took the banner over as the same situation read another way. A ringing
    /// question, or the open question the banner goes back to, takes no replies of the one before.
    mutating func show(_ question: CockpitQuestion, replacing: Bool) {
        if replacing, case let .showing(previous)? = states[question.sessionID], previous != question.id {
            successors = successors.mapValues { $0 == previous ? question.id : $0 }
            successors[previous] = question.id
        }
        states[question.sessionID] = .showing(question.id)
    }

    mutating func withdraw(_ session: SessionID) {
        states[session] = .withdrawn
    }

    /// Nil when nothing is known about the session this run (after a restart).
    func shows(_ id: String, of session: SessionID) -> Bool? {
        switch states[session] {
        case let .showing(shown): shown == id
        case .withdrawn: false
        case nil: nil
        }
    }

    /// The question that took over the banner of `id`, if one did.
    func successor(of id: String) -> String? {
        successors[id]
    }

    /// A question that closed: banners it took over no longer lead anywhere.
    mutating func forget(_ id: String) {
        successors = successors.filter { $0.value != id }
    }

    mutating func noteInput(to session: SessionID, at date: Date) {
        inputs[session] = max(date, inputs[session] ?? date)
    }

    func input(of session: SessionID) -> Date? {
        inputs[session]
    }
}
