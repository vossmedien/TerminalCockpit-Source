import CoreDomain
import Foundation

public extension BoardFollowUpTriage {
    /// Reads one open ticket's text; nil when it cannot be read.
    typealias Body = @MainActor (BoardIssueReference) async -> String?
    /// Hands a note to the lead of the step's project; false when there is no lead to take it.
    typealias Note = @MainActor (BoardFollowUp, String) -> Bool

    /// What a triage pass did: log lines, and the steps it holds back from creation this pass.
    struct PassResult: Sendable {
        public var events: [String] = []
        public var held: Set<String> = []
    }

    /// TC#414: runs before `BoardFollowUpService` creates tickets. Every step without a ticket whose repository is
    /// known is decided: a delivered lead note or a written comment takes it out of the ledger (`checkpoint` right
    /// after, so a crash never notes or comments twice); `.create` leaves it to the service. A step whose note
    /// found no lead, whose comment failed or whose candidate texts could not all be read is `held`: the caller
    /// keeps it from the service this pass and it is decided again next pass, until `BoardFollowUps.maxWait`.
    @MainActor @discardableResult
    static func run(
        _ ledger: inout BoardFollowUpLedger, items: [BoardItem], repository: (String) -> String?,
        board: any BoardPort, now: Date, body: Body, note: Note,
        checkpoint: @MainActor (BoardFollowUpLedger) -> Void = { _ in },
    ) async -> PassResult {
        var result = PassResult()
        var texts = TriageTexts()
        for followUp in ledger.ordered where followUp.reference == nil {
            guard let repo = repository(followUp.projectID) else { continue }
            let complete = await needsBodies(followUp)
                ? texts.read(bodyCandidates(followUp, repository: repo, items: items), body: body) : true
            let outcome = decide(followUp, repository: repo, items: items, bodies: texts.texts)
            guard let settled = await settle(
                followUp, outcome: outcome, complete: complete, age: now.timeIntervalSince(followUp.createdAt),
                board: board, note: note,
            ) else { continue }
            result.events.append(settled.event)
            if settled.done {
                ledger.remove(followUp.key)
                checkpoint(ledger)
            } else {
                result.held.insert(followUp.key)
            }
        }
        return result
    }

    /// Carries out one decision: nil leaves the step to the service, else whether it is done (out of the ledger)
    /// or held, with its log line.
    @MainActor
    private static func settle(
        _ followUp: BoardFollowUp, outcome: Outcome, complete: Bool, age: TimeInterval, board: any BoardPort,
        note: Note,
    ) async -> (done: Bool, event: String)? {
        let id = followUp.delegationID
        let expired = age >= BoardFollowUps.maxWait
        switch outcome {
        case .create:
            // Without every candidate's text a duplicate may hide: wait for a readable pass first.
            guard !complete, age < unreadableWait else { return nil }
            return (false, "held \(id): issue texts unreadable")
        case .leadNote:
            let noted = note(followUp, leadNote(followUp, outcome: outcome))
            return (
                noted || expired,
                "\(noted ? "lead note" : expired ? "dropped, no lead" : "held, no lead") for \(id)",
            )
        case let .comment(reference, words):
            let commented = await (try? board.comment(on: reference, text: comment(followUp, words: words))) != nil
            guard commented || expired else { return (false, "comment failed \(reference.text) for \(id), held") }
            let noted = note(followUp, leadNote(followUp, outcome: outcome, commented: commented))
            return (
                true,
                "\(commented ? "commented" : "comment failed") \(reference.text) for \(id)"
                    + (noted ? "" : ", no lead noted"),
            )
        }
    }
}

/// The issue texts one triage pass read; a text that could not be read is not asked for again in the pass.
struct TriageTexts {
    var texts: [BoardIssueReference: String] = [:]
    private var unreadable = Set<BoardIssueReference>()

    /// Reads the missing texts; false when one of `references` stays unreadable.
    @MainActor
    mutating func read(_ references: [BoardIssueReference], body: BoardFollowUpTriage.Body) async -> Bool {
        for reference in references where texts[reference] == nil && !unreadable.contains(reference) {
            if let text = await body(reference) {
                texts[reference] = text
            } else {
                unreadable.insert(reference)
            }
        }
        return references.allSatisfy { !unreadable.contains($0) }
    }
}
