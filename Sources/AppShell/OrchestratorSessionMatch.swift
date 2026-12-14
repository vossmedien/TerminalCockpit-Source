import CoreDomain
import Foundation

enum OrchestratorSessionMatch {
    enum Result {
        case session(WorkspaceSession)
        case ambiguous([SessionID])
        case none
    }

    /// Never a guess: "diese", "hier" or nothing is the tile the request came from; else the full
    /// ID, a unique ID start of six characters or more, a unique running "Projekt · Session", a
    /// unique running project. No partial names: "api" must never pick "api-gateway".
    static func resolve(
        _ reference: String?, origin: SessionID?, all: [WorkspaceSession], running: [WorkspaceSession],
    ) -> Result {
        let text = reference?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if ["", "diese", "hier", "this"].contains(text) {
            return origin.flatMap { id in all.first { $0.id == id } }.map(Result.session) ?? .none
        }
        let hex = text.filter { $0.isHexDigit || $0 == "-" }
        if hex.count == text.count, text.count >= 6 {
            let byID = all.filter { $0.id.rawValue.uuidString.lowercased().hasPrefix(text) }
            if !byID.isEmpty {
                return one(byID)
            }
        }
        // The Cockpit names twins "Projekt · Session · 1A2B3C": the title picks the twins, the ID start one.
        if let suffix = text.range(of: #" · [0-9a-f]{6,}$"#, options: .regularExpression) {
            let title = String(text[..<suffix.lowerBound])
            let start = String(text[suffix].dropFirst(3))
            let twins = all.filter {
                "\($0.project) · \($0.session)".lowercased() == title
                    && $0.id.rawValue.uuidString.lowercased().hasPrefix(start)
            }
            if !twins.isEmpty {
                return one(twins)
            }
        }
        let titled = running.filter { "\($0.project) · \($0.session)".lowercased() == text }
        if !titled.isEmpty {
            return one(titled)
        }
        return one(running.filter { $0.project.lowercased() == text })
    }

    /// The legacy lookup: the one session, or nil.
    static func session(_ text: String, all: [WorkspaceSession], running: [WorkspaceSession]) -> WorkspaceSession? {
        guard case let .session(session) = resolve(text, origin: nil, all: all, running: running) else { return nil }
        return session
    }

    private static func one(_ sessions: [WorkspaceSession]) -> Result {
        switch sessions.count {
        case 0: .none
        case 1: .session(sessions[0])
        default: .ambiguous(sessions.map(\.id))
        }
    }
}
