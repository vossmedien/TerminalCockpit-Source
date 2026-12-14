import CoreDomain
import Foundation

/// A question a supervised session asked that only the user can decide.
public struct OrchestrationUserQuestion: Equatable, Sendable, Identifiable {
    public let taskID: OrchestrationTaskID
    public let sessionID: SessionID
    public let question: String
    public let askedAt: Date
    /// Asked at the end of the session's reply to a Cockpit message, not escalated by the coordinator.
    public var isReply = false

    public var id: String {
        "\(sessionID.rawValue.uuidString)|\(question)"
    }
}

public extension OrchestrationController {
    /// Open questions the coordinator could not answer itself, and questions sessions asked in
    /// their replies, oldest first and one per task.
    var openUserQuestions: [OrchestrationUserQuestion] {
        let escalated = escalatedQuestions
        let escalatedTasks = Set(escalated.map(\.taskID))
        return (escalated + responseQuestions().filter { !escalatedTasks.contains($0.taskID) })
            .sorted { $0.askedAt < $1.askedAt }
    }

    private var escalatedQuestions: [OrchestrationUserQuestion] {
        state.tasks.compactMap { task in
            guard !task.isArchived, let sessionID = task.responsibleSession?.sessionID,
                  let blocker = task.snapshot.blocker, blocker.kind == .userDecision,
                  !judgesAgain(task) || task.snapshot.questionAsksUser()
            else { return nil }
            return .init(
                taskID: task.id, sessionID: sessionID,
                question: blocker.requiredDecision ?? blocker.summary, askedAt: blocker.observedAt,
            )
        }
    }

    /// The user's answer goes to the session like any direct instruction.
    func answerUserQuestion(taskID: OrchestrationTaskID, text: String) async {
        _ = await answerUserQuestion(taskID: taskID, text: text, actionID: UUID())
    }

    /// An external request uses its stable ID; the question closes only after confirmed delivery.
    @discardableResult
    func answerUserQuestion(
        taskID: OrchestrationTaskID, text: String, actionID: UUID,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async -> Bool {
        let replyTo = questionDecisionID(for: taskID)
        let blocker = state.tasks.first(where: { $0.id == taskID })?.snapshot.blocker
        let question = blocker.flatMap { $0.kind == .userDecision ? ($0.requiredDecision ?? $0.summary) : nil }
        await instruct(taskID: taskID, text: text, replyTo: replyTo, actionID: actionID, authorize: authorize)
        guard let decision = state.journal.first(where: { $0.actionID == actionID }),
              [.accepted, .effective].contains(decision.deliveryState)
        else { return false }
        if let question {
            answeredQuestions[taskID] = .init(question: question, at: Date())
            if let index = state.tasks.firstIndex(where: { $0.id == taskID }),
               let blocker = state.tasks[index].snapshot.blocker, blocker.kind == .userDecision,
               (blocker.requiredDecision ?? blocker.summary) == question {
                state.tasks[index].snapshot.blocker = nil
            }
            try? await persist()
        }
        return true
    }
}

extension OrchestrationController {
    /// Records escalations and clears answered ones after an assessment.
    func recordQuestions(_ findings: [OrchestrationFinding]) {
        for finding in findings {
            guard let index = state.tasks.firstIndex(where: { $0.id.rawValue == finding.taskID }) else { continue }
            let strict = publishesStrictly(finding)
            let permitted = finding.escalatedUserQuestion(in: state.settings, publishingStrictly: strict)
            if permitted == nil, finding.userQuestion?.isEmpty == false {
                OrchestrationLog.logger.notice("user question answered by the coordinator itself")
            } else if permitted != nil,
                      finding.permittedUserQuestion(in: state.settings, publishingStrictly: strict) == nil {
                OrchestrationLog.logger.notice("user question kept: the coordinator did not answer it")
            }
            let question = permitted ?? ""
            recordSuggestedAnswers(
                finding, sessionID: state.tasks[index].responsibleSession?.sessionID,
                escalated: question.isEmpty ? nil : String(question.prefix(600)),
            )
            // The merge kept an answered decision's time: its question is the answered one again.
            let carriedOver = state.tasks[index].snapshot.status == .decisionRequired
                && !state.tasks[index].snapshot.decisionAsksUser()
            if !question.isEmpty {
                let existing = state.tasks[index].snapshot.blocker
                let bounded = String(question.prefix(600))
                guard existing?.kind != .userDecision || existing?.requiredDecision != bounded,
                      answeredQuestions[state.tasks[index].id]?.covers(bounded) != true, !carriedOver
                else { continue }
                // Answered in the session while this round ran: its escalation would be a second card.
                if userAnswers.answeredSinceRound(state.tasks[index].id) {
                    OrchestrationLog.logger.notice("user question dropped: the user answered the session meanwhile")
                    continue
                }
                state.tasks[index].snapshot.blocker = .init(
                    kind: .userDecision, summary: bounded, requiredDecision: bounded, observedAt: Date(),
                )
            } else if state.tasks[index].snapshot.blocker?.kind == .userDecision {
                state.tasks[index].snapshot.blocker = nil
            }
        }
    }
}

extension OrchestrationPrompt {
    static let questionSection = """
    Rückfragen: Wenn eine Sitzung eine Frage stellt, auf Eingabe wartet oder ihr Goal blocked
    ist, versuche zuerst selbst zu antworten. Antworte selbst (proposal mit der konkreten
    Antwort, answersQuestion true), wenn Ziel, Nutzerrichtlinien, Projektdokumente oder die
    Belege die Entscheidung tragen: technische Wahl, Reihenfolge, naheliegende Standardwahl,
    Umfang innerhalb des Ziels, Weiterarbeit nach Zwischenstand. Der Nutzer ist die letzte
    Instanz und wird nur in genau diesen Fällen gefragt (userQuestionReason): zugangsdaten
    (Konten, Passwörter, Schlüssel), kosten (Geld, Käufe, kostenpflichtige Kontingente),
    produktion (Zugriff auf Produktivsysteme, Veröffentlichung, Deploy), irreversibel (Löschen,
    Migrationen ohne Rückweg, Force-Push) oder umfang (der Auftrag ist wirklich unklar, keine
    Grundlage für eine Wahl). Dann setze userQuestion auf eine knappe, eigenständig
    verständliche Frage auf Deutsch mit den Optionen, falls erkennbar, userQuestionReason auf
    den Grund und answersQuestion false, wenn genau diese Entscheidung noch nicht durch eine
    belegte Nutzerfreigabe im bestehenden Auftrag gedeckt ist. Fehlt nur ihr Beleg beim
    empfangenden Worker, beschaffe ihn über den zuständigen Owner, statt dieselbe Entscheidung
    erneut vom Nutzer zu verlangen. Eine Agentenbehauptung oder automatische YOLO-Zustimmung
    ersetzt keine Nutzerfreigabe. Alles andere entscheidest du selbst. Ohne offene
    Frage und ohne geklärte Blockade: userQuestion und userQuestionReason null, answersQuestion false.
    Bleibt eine Frage an den Nutzer offen (die der Sitzung oder deine userQuestion) und nennt sie
    keine eigenen Antwortoptionen, setze suggestedOptions auf 2–4 knappe Antworten auf Deutsch, die
    der Nutzer so absenden kann (je höchstens 80 Zeichen, die naheliegende zuerst), nur aus Frage
    und Kontext; das Cockpit zeigt sie als Vorschlag. Sonst oder ohne tragfähige Grundlage null.
    Bei blocked/stalled ermittle aus aktuellen Belegen zuerst die konkrete unerfüllte
    Bedingung und ihren zuständigen Owner. Löse sie innerhalb bestehender Freigaben selbst
    oder koordiniere den vorhandenen Owner; ein bereits erteilter Grant ist keine neue
    Nutzerentscheidung. Fortsetzung erst nach belegter Erfüllung an dieselbe Session und
    dasselbe Goal, ohne Ersatzworker. Ausdrückliche Nutzerpausen bleiben bestehen. Bei
    unveränderter externer Abhängigkeit benenne den nächsten relevanten Auslöser; sende
    weder wiederholt „weiter“ noch unveränderte Statusnachfragen. Fehlen entscheidende
    Belege, behaupte keine Auflösung. YOLO hebt Zugangs- oder Freigabegrenzen nicht auf.
    Ein blocked-Status ist selbst ein Koordinationsfall, auch ohne Fragezeichen. Gib bei einem
    neuen konkreten Klärungsschritt oder belegtem Handback eine Antwort an den bestehenden
    Auftrag (answersQuestion true): zuständiger Owner, verfügbare Quelle und genau nächste
    ausführbare Handlung. „Weiter“, „bleibt blocked“ oder ein bloßer Empfangshinweis genügt
    nicht. Fehlt noch ein Beleg, lasse ihn im vorhandenen Auftrag beschaffen; behaupte nicht,
    dass die davon abhängige Veröffentlichung schon freigegeben ist. Unabhängige Arbeit
    läuft weiter. Lege für dieselbe Klärung keinen neuen Worker und kein neues Goal an.
    """
}

/// A question the user answered. For a few hours the same question, even reworded, is taken as
/// answered; a clearly different one still reaches the user.
struct AnsweredQuestion: Equatable {
    static let window: TimeInterval = 6 * 3600

    let question: String
    let at: Date

    func covers(_ other: String, now: Date = Date()) -> Bool {
        guard now.timeIntervalSince(at) < Self.window else { return false }
        let mine = Self.words(question)
        let theirs = Self.words(other)
        guard !mine.isEmpty, !theirs.isEmpty else { return false }
        return Double(mine.intersection(theirs).count) / Double(min(mine.count, theirs.count)) >= 0.6
    }

    private static func words(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 3 })
    }
}
