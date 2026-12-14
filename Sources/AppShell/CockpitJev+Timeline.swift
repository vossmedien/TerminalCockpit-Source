import CoreDomain
import Foundation

extension CockpitJev {
    static let timelineMarker = "(Jev)"

    /// Every verdict as a history line with question, answer, confidence and cost. Live verdicts count as
    /// important; shadow verdicts appear under "Alle" only.
    func timelineEvents(includeAll: Bool) -> [OrchestrationChatMessage] {
        let records = recent.suffix(includeAll ? 300 : 1000).filter { includeAll || $0.mode == .live }
        let lines = records.suffix(includeAll ? 300 : 60).map { record in
            OrchestrationChatMessage(
                id: record.id, role: .coordinator, text: Self.line(for: record), createdAt: record.at, isEvent: true,
            )
        }
        return lines + skippedRounds
    }

    func noteSkippedRound(_ records: [DecisionRecord]) {
        guard !records.isEmpty else { return }
        let projects = records.map { "\($0.project) (\(Self.verdictTitle($0.verdict)))" }.joined(separator: ", ")
        let text = String(
            localized: "**Orchestrator-Runde übersprungen \(Self.timelineMarker)** · \(projects)",
            bundle: .main,
        )
        skippedRounds = Array((skippedRounds + [.init(role: .coordinator, text: text, isEvent: true)]).suffix(50))
    }

    static func line(for record: DecisionRecord) -> String {
        let mode = record.mode == .live
            ? String(localized: "entschieden", bundle: .main)
            : String(localized: "Schatten", bundle: .main)
        let confidence = record.confidence.formatted(.number.precision(.fractionLength(2)))
        let cost = record.costUSD.formatted(.currency(code: "USD").precision(.significantDigits(2)))
        return String(
            localized: """
            **\(siteTitle(record.site)) \(timelineMarker)** · \(record.project): \(verdictTitle(record.verdict)) \
            · Konfidenz \(confidence) · \(cost) · \(mode)
            """,
            bundle: .main,
        )
    }

    static func siteTitle(_ site: DecisionSite) -> String {
        switch site {
        case .questionKind: String(localized: "Art der Rückfrage", bundle: .main)
        case .sessionState: String(localized: "Stand der Session", bundle: .main)
        case .responder: String(localized: "Wer antwortet", bundle: .main)
        case .turnEnd: String(localized: "Turn braucht dich", bundle: .main)
        case .approval: String(localized: "Terminal-Freigabe", bundle: .main)
        case .sessionStart: String(localized: "Start mit Plan", bundle: .main)
        }
    }

    static func verdictTitle(_ verdict: String) -> String {
        verdictTitles[verdict] ?? verdict
    }

    private static let verdictTitles: [String: String] = [
        "yes_no": String(localized: "Ja/Nein", bundle: .main),
        "choice": String(localized: "Auswahl", bundle: .main),
        "open": String(localized: "offen", bundle: .main),
        "credentials": String(localized: "Zugangsdaten", bundle: .main),
        "money": String(localized: "Geld", bundle: .main),
        "push_merge": String(localized: "Push/Merge", bundle: .main),
        "working": String(localized: "arbeitet", bundle: .main),
        "needs_user": String(localized: "braucht dich", bundle: .main),
        "orchestrator_can_answer": String(localized: "Orchestrator kann antworten", bundle: .main),
        "stuck": String(localized: "hängt", bundle: .main),
        "done": String(localized: "fertig", bundle: .main),
        "orchestrator": String(localized: "Orchestrator", bundle: .main),
        "direct": String(localized: "ohne Plan", bundle: .main),
        "plan_routine": String(localized: "Plan, Routine", bundle: .main),
        "plan_review": String(localized: "Plan, prüft der Nutzer", bundle: .main),
        "user": String(localized: "du", bundle: .main),
        "asks_user": String(localized: "fragt dich", bundle: .main),
        "informs": String(localized: "berichtet nur", bundle: .main),
        ApprovalVerdict.approve: String(localized: "zustimmen", bundle: .main),
        ApprovalVerdict.hold: String(localized: "dir vorlegen", bundle: .main),
    ]
}
