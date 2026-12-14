import CoreDomain
import Foundation

/// How a new session starts and why, for the start receipt.
struct NewSessionPlanChoice: Equatable {
    var approval: SessionPlanApproval?
    var reason: String
    var decisionID: UUID?
}

/// "Mit Plan beginnen": the user's choice stands; "Automatisch" asks Jev once right before launch,
/// like the external delegation's model hint. Only a live `sessionStart` verdict above its threshold
/// starts with a plan; off, shadow, no answer within the deadline or a weak verdict start without
/// one, as before.
@MainActor
enum NewSessionPlanJev {
    static func choice(
        _ start: SessionPlanStart, record: DecisionRecord?, mode: DecisionMode, threshold: Double,
    ) -> NewSessionPlanChoice {
        switch start {
        case .plan:
            .init(approval: .user, reason: String(
                localized: "Mit Plan: von dir gewählt; den Plan gibst du frei.", bundle: .main,
            ))
        case .direct:
            .init(approval: nil, reason: String(localized: "Ohne Plan: von dir gewählt.", bundle: .main))
        case .automatic:
            automatic(record: record, mode: mode, threshold: threshold)
        }
    }

    private static func automatic(record: DecisionRecord?, mode: DecisionMode, threshold: Double)
        -> NewSessionPlanChoice {
        guard mode != .off else {
            return .init(approval: nil, reason: String(
                localized: "Planstart automatisch: Jev ist für dieses Projekt aus; Start ohne Plan.", bundle: .main,
            ))
        }
        guard let record else {
            return .init(approval: nil, reason: String(
                localized: """
                Planstart automatisch: keine Jev-Antwort (Fehler oder länger als 3 s); Start ohne Plan.
                """,
                bundle: .main,
            ))
        }
        let verdict = CockpitJev.verdictTitle(record.verdict)
        guard mode == .live, record.mode == .live else {
            return .init(approval: nil, reason: String(
                localized: """
                Planstart automatisch: Jev schlägt „\(verdict)“ vor, beobachtet hier aber nur; Start ohne Plan.
                """,
                bundle: .main,
            ), decisionID: record.id)
        }
        guard let start = DecisionCatalog.PlanStart(rawValue: record.verdict), record.confidence >= threshold else {
            return .init(approval: nil, reason: String(
                localized: "Planstart automatisch: Jev-Urteil unter der Schwelle; Start ohne Plan.", bundle: .main,
            ), decisionID: record.id)
        }
        let confidence = record.confidence.formatted(.number.precision(.fractionLength(2)))
        return .init(approval: start.approval, reason: liveReason(start, confidence: confidence), decisionID: record.id)
    }

    private static func liveReason(_ start: DecisionCatalog.PlanStart, confidence: String) -> String {
        switch start {
        case .direct:
            String(localized: "Jev: ohne Plan, überschaubarer Auftrag (Konfidenz \(confidence)).", bundle: .main)
        case .planRoutine:
            String(
                localized: """
                Jev: mit Plan, Routine; im YOLO-Modus darf der Orchestrator ihn freigeben \
                (Konfidenz \(confidence)).
                """,
                bundle: .main,
            )
        case .planReview:
            String(
                localized: """
                Jev: mit Plan, großer oder riskanter Auftrag; den Plan gibst du frei \
                (Konfidenz \(confidence)).
                """,
                bundle: .main,
            )
        }
    }
}

extension CockpitRootView {
    static let planStartJevDeadline: Duration = .seconds(3)

    /// The plan start of a new session. A retry of an already planned launch keeps its recorded
    /// choice, so a second verdict can never turn the same intent into a conflicting one.
    func newSessionPlanChoice(
        _ start: SessionPlanStart, task: String, project: String, intentID: String? = nil,
    ) async -> NewSessionPlanChoice {
        if let intentID, let plan = NativeInstructionJournal.shared.records[intentID]?.receipt.launchPlan {
            return .init(approval: plan.planApproval, reason: String(
                localized: "Planstart wie beim ersten Versuch festgelegt.", bundle: .main,
            ))
        }
        let jev = CockpitJev.shared
        let mode = jev.mode(.sessionStart, project: project)
        guard start == .automatic, mode != .off else {
            return NewSessionPlanJev.choice(start, record: nil, mode: mode, threshold: 1)
        }
        let request = DecisionRequest(
            sites: [.sessionStart], project: project, sessionID: nil,
            state: DecisionState(goal: task, screenTail: task, lastMessage: "", contract: nil),
            baselines: [.sessionStart: DecisionCatalog.PlanStart.direct.rawValue],
        )
        let record = await Self.firstResult(within: Self.planStartJevDeadline) {
            await jev.consult(request)[.sessionStart]
        }
        return NewSessionPlanJev.choice(
            start, record: record, mode: mode, threshold: jev.settings.threshold(for: .sessionStart),
        )
    }
}
