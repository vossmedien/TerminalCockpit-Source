import DesignSystem
import SwiftUI

/// What a card shows, the core ring segments and the situation bar counts (board „Leitstand“,
/// docs/design/2026-11-13-canvas-signal): the shared status grouped once more for the user's eye.
/// Coral means "you are up": a question waits for the user, or the session hangs.
enum CanvasSignalState: String, CaseIterable, Sendable {
    case waiting
    case working
    case review
    case blocked
    case done
    case idle
    case stopped

    /// The ring's order, as on the board.
    static let ring: [Self] = [.waiting, .working, .review, .blocked, .done]

    init(_ session: CanvasSessionInput, worker: CanvasWorkerState? = nil) {
        switch session.status {
        case .question: self = .waiting
        case .stuck: self = .blocked
        case .working: self = .working
        case .stopped: self = .stopped
        case .idle:
            switch worker {
            case .reported: self = .review
            case .adopted: self = .done
            case .open, .running, nil: self = session.shared == .done ? .done : .idle
            }
        }
    }

    /// Needs the user: counted by "Wartet auf dich" and the attention queue.
    var needsUser: Bool {
        self == .waiting || self == .blocked
    }

    /// The full colour of the dot and the ring segment.
    var fill: Color {
        switch self {
        case .waiting: CockpitSignal.action
        case .working: CockpitSignal.working
        case .review: CockpitSignal.review
        case .blocked: CockpitSignal.actionText
        case .done: CockpitSignal.done
        case .idle: CockpitSignal.secondary
        case .stopped: CockpitSignal.trackOff
        }
    }

    /// The status word's colour, with text contrast in both appearances.
    var text: Color {
        switch self {
        case .waiting, .blocked: CockpitSignal.actionText
        case .working: CockpitSignal.workingText
        case .review: CockpitSignal.review
        case .done: CockpitSignal.doneText
        case .idle, .stopped: CockpitSignal.secondary
        }
    }

    /// The glyph inside a filled dot.
    var glyph: String {
        switch self {
        case .waiting: "?"
        case .review: "•"
        case .done: "✓"
        case .blocked: "!"
        case .working, .idle, .stopped: ""
        }
    }

    /// The symbol a status filter shows next to its word.
    var symbol: String {
        switch self {
        case .waiting: "questionmark.circle.fill"
        case .working: "circle.dashed"
        case .review: "eye.circle.fill"
        case .blocked: "exclamationmark.circle"
        case .done: "checkmark.circle.fill"
        case .idle: "circle"
        case .stopped: "stop.circle"
        }
    }

    /// The word a card leads with; idle and stopped keep the shared word of the sidebar.
    func title(_ session: CanvasSessionInput) -> String {
        switch self {
        case .waiting: String(localized: "Wartet auf dich", bundle: .main)
        case .review: String(localized: "Bitte prüfen", bundle: .main)
        case .blocked: String(localized: "hängt", bundle: .main)
        case .working: String(localized: "arbeitet", bundle: .main)
        case .done: String(localized: "fertig", bundle: .main)
        case .idle, .stopped: CanvasText.statusTitle(session)
        }
    }
}
