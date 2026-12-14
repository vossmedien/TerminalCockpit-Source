import SwiftUI

public extension CockpitSignal {
    /// The colour role of a state (board docs/design/2026-11-20-signal-alle-bereiche, artboard `Regeln`,
    /// "Farbrollen für Zustände"). Views name the role, never a system colour; a role is never shown by
    /// colour alone, its `label` or a symbol stands beside it.
    enum Role: String, CaseIterable, Sendable {
        /// "Wartet auf dich": the only role on coral.
        case yourTurn
        case error
        /// "Hinweis / Auftrag".
        case info
        case working
        /// "Bitte prüfen".
        case review
        /// "Erledigt / Abschluss".
        case done
        case release
        case decision
        /// Plain facts on a badge (branch, counts).
        case neutral
        /// Background facts (runtime, "Hintergrund").
        case muted

        /// Text and symbols in this role, readable on `surface` and `surfaceRaised` in both appearances.
        public var text: Color {
            switch self {
            case .yourTurn, .error: CockpitSignal.actionText
            case .info: CockpitSignal.info
            case .working: CockpitSignal.workingText
            case .review: CockpitSignal.review
            case .done: CockpitSignal.doneText
            case .release, .decision, .neutral: CockpitSignal.paper
            case .muted: CockpitSignal.secondary
            }
        }

        /// The full colour of a filled mark; `nil` draws a ring. Filled means "done" or "your turn",
        /// a ring means open or a hint.
        public var fill: Color? {
            switch self {
            case .yourTurn: CockpitSignal.action
            case .done: CockpitSignal.done
            case .release: CockpitSignal.paper
            case .error, .info, .working, .review, .decision, .neutral, .muted: nil
            }
        }

        /// The ring's or fill's colour of a status mark.
        public var mark: Color {
            fill ?? text
        }

        public var isFilled: Bool {
            fill != nil
        }

        /// The word VoiceOver reads instead of the colour.
        public var label: String {
            switch self {
            case .yourTurn: String(localized: "Wartet auf dich", bundle: .main)
            case .error: String(localized: "Fehler", bundle: .main)
            case .info: String(localized: "Hinweis", bundle: .main)
            case .working: String(localized: "In Arbeit", bundle: .main)
            case .review: String(localized: "Bitte prüfen", bundle: .main)
            case .done: String(localized: "Erledigt", bundle: .main)
            case .release: String(localized: "Release", bundle: .main)
            case .decision: String(localized: "Entscheidung", bundle: .main)
            case .neutral, .muted: ""
            }
        }

        /// "Role: title" for status roles, the title alone for plain facts or when the title is the word.
        public func accessibilityLabel(for title: String) -> String {
            label.isEmpty || label == title ? title : "\(label): \(title)"
        }
    }

    /// The colour role of a state; the same as `Role.text`, for call sites that only need the colour.
    static func role(_ role: Role) -> Color {
        role.text
    }
}

/// A role's status mark: a filled dot for done, release and "your turn", a 2-pt ring otherwise.
public struct CockpitSignalRoleMark: View {
    private let role: CockpitSignal.Role
    private let size: CGFloat

    /// `size` 14–18 pt (artboard `Regeln`, "Symbolgröße").
    public init(_ role: CockpitSignal.Role, size: CGFloat = 14) {
        self.role = role
        self.size = size
    }

    public var body: some View {
        Group {
            if let fill = role.fill {
                Circle().fill(fill)
            } else {
                Circle().strokeBorder(role.mark, lineWidth: 2)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
