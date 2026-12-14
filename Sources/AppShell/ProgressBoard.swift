import CoreDomain
import Foundation

/// "Fortschritt": every session in one of five lanes, read from the shared status the canvas shows.
enum ProgressLane: CaseIterable, Identifiable {
    case needsYou
    case running
    case finished
    case resting
    case stopped

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .needsYou: String(localized: "Wartet auf dich", bundle: .main)
        case .running: String(localized: "Läuft", bundle: .main)
        case .finished: String(localized: "Liste erledigt", bundle: .main)
        // As in the sidebar: open, nothing runs (ready, done, held by a limit or not read yet).
        case .resting: String(localized: "Offen", bundle: .main)
        case .stopped: String(localized: "Gestoppt", bundle: .main)
        }
    }

    /// Lanes that start folded: nothing in them moves.
    var isFolded: Bool {
        self == .resting || self == .stopped
    }

    /// A question or a failure needs the user; work of any kind runs; a finished list counts as
    /// done while the session rests; a limit, like everything else that runs nothing, is open.
    static func of(_ session: CanvasSessionInput) -> Self {
        let needsYou = session.shared.map { $0 == .waiting || $0 == .failed }
            ?? [.question, .stuck].contains(session.status)
        if needsYou {
            return .needsYou
        }
        if session.shared?.isBusy ?? (session.status == .working) {
            return .running
        }
        if session.checklist?.isComplete == true {
            return .finished
        }
        return (session.shared.map { $0 == .stopped } ?? (session.status == .stopped)) ? .stopped : .resting
    }

    static func lanes(_ sessions: [CanvasSessionInput]) -> [(lane: Self, sessions: [CanvasSessionInput])] {
        allCases.map { lane in (lane, sessions.filter { of($0) == lane }) }
    }
}
