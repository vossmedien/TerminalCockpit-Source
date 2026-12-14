import Foundation

/// The one calm line under a session's title: the shared status word, and while the main agent
/// works what it does, read from the orchestrator's current step, never from terminal output.
enum CanvasStateLine {
    private static let activities: [(words: [String], text: String)] = [
        (["test", "xctest", "playwright"], String(localized: "testet", bundle: .main)),
        (["build", "kompil", "compil", "xcodebuild"], String(localized: "baut", bundle: .main)),
        (["deploy", "release", "veröffentlich"], String(localized: "veröffentlicht", bundle: .main)),
        (["lint", "format"], String(localized: "prüft Stil", bundle: .main)),
        (["commit", "push", "merge"], String(localized: "committet", bundle: .main)),
        (["review", "prüf", "verifi", "check"], String(localized: "prüft", bundle: .main)),
        (
            ["recherch", "research", "analys", "untersuch", "lies", "read"],
            String(localized: "recherchiert", bundle: .main),
        ),
        (["implement", "schreib", "baue", "refactor", "fix"], String(localized: "schreibt Code", bundle: .main)),
    ]

    /// A step says what the work is only while a turn runs; a blocker says what the failure is.
    /// Every other state reads as the shared word, the same as in the sidebar and the tile.
    static func resolve(status: SessionStatus, step: String?, blocker: String?) -> String {
        switch status {
        case .working: activity(in: step) ?? status.title
        case .failed: blocker.map(short) ?? status.title
        default: status.title
        }
    }

    static func activity(in step: String?) -> String? {
        guard let step = step?.lowercased(), !step.isEmpty else { return nil }
        return activities.first { entry in entry.words.contains { step.contains($0) } }?.text
    }

    private static func short(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > 60 ? String(line.prefix(59)) + "…" : line
    }

    /// The words after a card's status: the open question or permission, the activity or blocker, a
    /// worker's result, else the goal or last message (`CanvasText.detail`).
    static func card(
        _ session: CanvasSessionInput,
        state: CanvasSignalState,
        delegation: CanvasDelegation?,
    ) -> String? {
        let detail = CanvasText.detail(session)
        let words = state.title(session)
        switch state {
        case .waiting:
            return session.approval ?? (detail.kind == .question ? detail.text : session.stateLine)
        case .working, .blocked:
            if let line = session.stateLine, line.caseInsensitiveCompare(words) != .orderedSame,
               line != CanvasText.statusTitle(session) {
                return line
            }
            return detail.kind == .none ? nil : detail.text
        case .review:
            return String(localized: "Ergebnis gemeldet", bundle: .main)
        case .done:
            return delegation?.state == .adopted ? String(localized: "übernommen", bundle: .main)
                : detail.kind == .none ? nil : detail.text
        case .idle, .stopped:
            return detail.kind == .none ? nil : detail.text
        }
    }
}
