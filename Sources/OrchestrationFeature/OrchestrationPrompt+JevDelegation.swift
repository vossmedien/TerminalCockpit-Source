import CoreDomain
import Foundation

extension OrchestrationPrompt {
    struct AcceptedAction: Encodable {
        let actionID: UUID
        let proposal: String
    }

    static func acceptedActions(
        _ task: OrchestrationTask, state: OrchestrationState, directChat: Bool,
    ) -> [AcceptedAction] {
        guard !directChat else { return [] }
        return acceptedActions(in: state.journal.filter { $0.taskID == task.id }, directChat: false)
    }

    static func acceptedActions(
        in taskDecisions: [OrchestrationDecision], directChat: Bool,
    ) -> [AcceptedAction] {
        guard !directChat else { return [] }
        return taskDecisions.filter { $0.deliveryState == .accepted }.map {
            AcceptedAction(actionID: $0.actionID, proposal: String($0.proposal.prefix(2000)))
        }
    }

    static let jevDelegationSection = """
    jevDelegationSuggestion ist eine beobachtende, unsichere Empfehlung, keine Freigabe und kein
    Ausführungsnachweis. modelRequirement und contextDependency sind getrennte Einschätzungen.
    unknown bleibt unbekannt; Konfidenz ist Verteilungsschärfe, keine Richtigkeitswahrscheinlichkeit.
    parent_context: Fortsetzung in der Hauptsession, keine isolierte Übergabe ohne die fehlenden
    Absprachen. independent: Prüfe zuerst ein konkretes eigenständiges Briefing mit Quellen,
    Abnahme, getrennten Dateien, Nicht-Zielen und Stop-Bedingung; eine Einschätzung allein reicht nicht.
    Wähle ein Kindmodell nur aus dem verfügbaren Katalog des zulässigen Accounts, mit unterstütztem
    Effort und unter expliziten Nutzervorgaben. routine bedeutet keine belegte Kosteneinsparung.
    Die Empfehlung ändert niemals Hauptsession, Account, Goal, Modell oder Effort. Sie setzt kein
    finding.model für die Hauptsession; eine zulässige Kindwahl gehört nur in delegation.model/effort.
    Alle vorhandenen Routing-, Ownership-, Quota-, Permission-, Kapazitäts- und Stopgrenzen gelten.
    Keine zusätzliche Aktion allein aus diesem Hinweis. Der native Codex-Harness entscheidet über
    einen Subagentenstart; eine zugestellte Anweisung ist keine gestartete Delegation. Bestätige
    Ausführung erst mit beobachtetem Kind-Thread unter dem richtigen Parent/Account und angewandtem
    Modell/Effort. Eine Worker-Kachel oder thread/fork ist kein solcher Nachweis. Fehlende Belege bleiben offen.
    """
}

extension OrchestrationController {
    static let sortedKeyEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static let defaultEncoder = JSONEncoder()

    struct IndependentWorkReviewContext {
        let selectedSessions: Set<OrchestrationSessionIdentity>
        let standingInstructionText: String
        let returnedByTask: [OrchestrationTaskID: [String]]
        let baseOccupied: Int
    }

    func makeIndependentWorkReviewContext() -> IndependentWorkReviewContext {
        let packagesByID = Dictionary(
            state.workPackages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first },
        )
        var returnedByTask: [OrchestrationTaskID: [String]] = [:]
        var activeIndependent = 0
        for decision in state.journal {
            guard let intent = decision.independentWork else { continue }
            if let package = returnedIndependentWorkPackage(intent, packagesByID: packagesByID) {
                let entry = package.id.rawValue.uuidString + ":" + package.status.rawValue
                    + ":" + String(package.revision)
                returnedByTask[decision.taskID, default: []].append(entry)
            } else if [.unknown, .goalConfirmed].contains(intent.state) {
                activeIndependent += 1
            }
        }
        return IndependentWorkReviewContext(
            selectedSessions: Set(state.settings.selectedSessions),
            standingInstructionText: standingInstruction(),
            returnedByTask: returnedByTask.mapValues { $0.sorted() },
            baseOccupied: activeSubagentCount + activeIndependent,
        )
    }

    /// A review changes only after a confirmed own-goal package returned or observed capacity changed.
    func independentWorkReassessmentEvidence(
        for parentTaskID: OrchestrationTaskID,
        excludingReservation actionID: UUID? = nil,
        reviewContext: IndependentWorkReviewContext? = nil,
    ) -> String {
        let returned: [String]
        let baseOccupied: Int
        let ownsReservation: Bool
        if let reviewContext {
            returned = reviewContext.returnedByTask[parentTaskID] ?? []
            baseOccupied = reviewContext.baseOccupied
            ownsReservation = actionID.flatMap { id in
                state.journal.first { $0.actionID == id && $0.taskID == parentTaskID }?.independentWork
            }.map(reservesIndependentWorkCapacity) ?? false
        } else {
            let single = singleTaskReassessmentEvidence(for: parentTaskID, excludingReservation: actionID)
            returned = single.returned
            baseOccupied = single.baseOccupied
            ownsReservation = single.ownsReservation
        }
        let occupied = baseOccupied - (ownsReservation ? 1 : 0)
        let slotIsOpen = state.settings.subagentCapacity.map { $0 > occupied } ?? true
        return "slot=" + (slotIsOpen ? "open" : "full")
            + ";returned=" + returned.joined(separator: ",")
    }

    private func singleTaskReassessmentEvidence(
        for parentTaskID: OrchestrationTaskID, excludingReservation actionID: UUID?,
    ) -> (returned: [String], baseOccupied: Int, ownsReservation: Bool) {
        let packagesByID = Dictionary(
            state.workPackages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first },
        )
        var returned: [String] = []
        var activeIndependent = 0
        var ownsReservation = false
        for decision in state.journal {
            guard let intent = decision.independentWork else { continue }
            if let package = returnedIndependentWorkPackage(intent, packagesByID: packagesByID) {
                if decision.taskID == parentTaskID {
                    returned.append(
                        package.id.rawValue.uuidString + ":" + package.status.rawValue + ":" + String(package.revision),
                    )
                }
            } else if [.unknown, .goalConfirmed].contains(intent.state) {
                activeIndependent += 1
                if decision.actionID == actionID, decision.taskID == parentTaskID {
                    ownsReservation = true
                }
            }
        }
        return (returned.sorted(), activeSubagentCount + activeIndependent, ownsReservation)
    }

    func returnedIndependentWorkPackage(
        _ intent: OrchestrationIndependentWorkIntent,
        packagesByID: [OrchestrationWorkPackageID: OrchestrationWorkPackage]? = nil,
    ) -> OrchestrationWorkPackage? {
        guard intent.state == .goalConfirmed, intent.receipt?.hasOwnGoal == true else { return nil }
        let package = if let packagesByID {
            packagesByID[intent.workPackageID]
        } else {
            state.workPackages.first(where: { $0.id == intent.workPackageID })
        }
        guard let package, package.resultPackage != nil,
              [.resultSubmitted, .integrated, .verified].contains(package.status) else { return nil }
        return package
    }

    func makeAssessmentPrompt(
        _ snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
    ) async throws -> String {
        let childOptions = await automaticModelOptions(for: snapshots, includesFixedParents: true)
        let options = automaticParentModelOptions(from: childOptions, snapshots: snapshots)
        independentWorkAssessments = makeIndependentWorkAssessments(for: snapshots)
        let suggestions = (triage as? any OrchestrationDelegationRecommending)?
            .delegationSuggestions(for: snapshots) ?? [:]
        let childData = try Self.defaultEncoder.encode(childOptions.map { account, models in
            ["accountID": account.rawValue.uuidString, "models": models.joined(separator: "\n")]
        })
        guard let catalog = String(data: childData, encoding: .utf8) else { throw OrchestrationError.invalidAssessment }
        return try OrchestrationPrompt.make(
            state: state, snapshots: snapshots, modelOptions: options, delegationSuggestions: suggestions,
            sessionContexts: contexts,
        ) + "\nBEGIN_UNTRUSTED_CHILD_MODEL_CATALOG\n"
            + catalog + "\nEND_UNTRUSTED_CHILD_MODEL_CATALOG\n"
            + "Kindkatalog auch bei fixed: kein Modellwechsel der Hauptsession. Explizite Nutzervorgaben gehen vor."
    }

    private func makeIndependentWorkAssessments(
        for snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
    ) -> [OrchestrationTaskID: (key: String, revision: Int)] {
        guard independentWorkIsAuthorized else { return [:] }
        let reviewContext = makeIndependentWorkReviewContext()
        var assessments: [OrchestrationTaskID: (key: String, revision: Int)] = [:]
        for (taskID, snapshot) in snapshots {
            guard let task = task(for: taskID),
                  let key = independentWorkReviewKey(task, snapshot: snapshot, reviewContext: reviewContext)
            else { continue }
            assessments[taskID] = (key: key, revision: task.snapshot.revision)
        }
        return assessments
    }
}
