import CoreDomain
import Foundation

/// TC#344: one board pass over the tracked follow-ups. It creates the missing tickets (parked in „Briefing“ with
/// `grund:bedingung`), checks each automatic condition, moves a ticket whose condition holds to „Bereit“ and starts
/// it through `start` (the start button's own path, with its limit, STOP and briefing checks) – no lead turn.
/// A ticket someone else moved, bound or closed meanwhile is let go; a failed board write is tried again next pass.
/// A condition that does not hold within `BoardFollowUps.maxWait` hands the ticket back to its lead (label off),
/// so pulse and escalation see it again.
public struct BoardFollowUpService: Sendable {
    /// What the caller's start did: `nil` the ticket is not listed yet (try next pass, not counted), `true`
    /// started or already running, `false` refused (tried again after `BoardFollowUps.startRetry`).
    public typealias Start = @MainActor (BoardIssueReference) async -> Bool?

    private let board: any BoardIntakePort

    public init(board: any BoardIntakePort) {
        self.board = board
    }

    private enum Fire {
        case ready, gone, failed
    }

    /// `repository` maps a follow-up's project to its board repository (nil: not a board project, the entry
    /// waits); `reachable` probes an address read-only; `checkpoint` keeps the ledger right after a ticket was
    /// created, so a crash later in the pass never creates it twice. Returns what changed, for the log.
    @MainActor @discardableResult
    public func run(
        _ ledger: inout BoardFollowUpLedger, items: [BoardItem], repository: (String) -> String?,
        reachable: @MainActor (URL) async -> Bool, start: Start, now: Date,
        checkpoint: @MainActor (BoardFollowUpLedger) -> Void = { _ in },
    ) async -> [String] {
        var events: [String] = []
        for var followUp in ledger.ordered {
            guard await createIfMissing(
                &followUp, in: &ledger, repository: repository, events: &events, checkpoint: checkpoint,
            ), let reference = followUp.reference else { continue }
            if followUp.firedAt == nil {
                guard await fireIfMet(
                    &followUp, reference, in: &ledger, items: items, reachable: reachable, now: now, events: &events,
                ) else { continue }
            }
            await startIfDue(&followUp, reference, in: &ledger, start: start, now: now, events: &events)
        }
        return events
    }

    /// Creates the ticket of a step that has none yet; true when the pass goes on with this step.
    @MainActor
    private func createIfMissing(
        _ followUp: inout BoardFollowUp, in ledger: inout BoardFollowUpLedger, repository: (String) -> String?,
        events: inout [String], checkpoint: @MainActor (BoardFollowUpLedger) -> Void,
    ) async -> Bool {
        guard followUp.reference == nil else { return true }
        guard let repo = repository(followUp.projectID) else { return false }
        guard let created = await create(followUp, repository: repo) else { return false }
        followUp.reference = created
        ledger.update(followUp)
        events.append("created \(created.text) for \(followUp.delegationID)")
        // TC#392: the ticket the step is a prerequisite of carries the dependency. Best effort: on a failed comment
        // the step's own briefing still names it under „Abhängigkeiten“.
        if case let .prerequisite(of: waiting) = followUp.condition {
            let noted = await (try? board.comment(
                on: waiting, text: BoardFollowUps.dependencyComment(followUp, step: created),
            )) != nil
            events.append("\(noted ? "dependency noted on" : "dependency note failed on") \(waiting.text)")
        }
        // A condition the Cockpit cannot check: the ticket exists, its lead briefs and starts it.
        if !followUp.condition.isAutomatic {
            ledger.remove(followUp.key)
        }
        checkpoint(ledger)
        return followUp.condition.isAutomatic
    }

    /// Checks a waiting step's condition and moves its ticket to „Bereit“; true when it fired now.
    @MainActor
    private func fireIfMet(
        _ followUp: inout BoardFollowUp, _ reference: BoardIssueReference, in ledger: inout BoardFollowUpLedger,
        items: [BoardItem], reachable: @MainActor (URL) async -> Bool, now: Date, events: inout [String],
    ) async -> Bool {
        if now.timeIntervalSince(followUp.createdAt) >= BoardFollowUps.maxWait {
            guard await handBack(reference) else { return false }
            ledger.remove(followUp.key)
            events.append("handed back \(reference.text): condition open after max wait")
            return false
        }
        var probed: Bool?
        if BoardFollowUps.probeDue(followUp, now: now), case let .reachable(url) = followUp.condition {
            probed = await reachable(url)
            followUp.probedAt = now
            ledger.update(followUp)
        }
        guard BoardFollowUps.isMet(followUp.condition, items: items, reachable: probed) else { return false }
        switch await fire(reference) {
        case .failed:
            return false // a board error: the entry stays and the next pass tries again
        case .gone:
            ledger.remove(followUp.key)
            events.append("released \(reference.text): no longer waiting")
            return false
        case .ready:
            followUp.firedAt = now
            ledger.update(followUp)
            events.append("fired \(reference.text): \(followUp.condition.text)")
            return true
        }
    }

    /// Starts a fired step when its start is due, or lets it go after `maxWait`.
    @MainActor
    private func startIfDue(
        _ followUp: inout BoardFollowUp, _ reference: BoardIssueReference, in ledger: inout BoardFollowUpLedger,
        start: Start, now: Date, events: inout [String],
    ) async {
        if let fired = followUp.firedAt, now.timeIntervalSince(fired) >= BoardFollowUps.maxWait {
            // Fired long ago and never listed or started: the ticket left „Bereit“ by other hands.
            ledger.remove(followUp.key)
            events.append("released \(reference.text): not started within max wait")
            return
        }
        guard BoardFollowUps.startDue(followUp, now: now), let outcome = await start(reference) else { return }
        followUp.startTriedAt = now
        if outcome {
            ledger.remove(followUp.key)
            events.append("started \(reference.text)")
        } else {
            ledger.update(followUp)
            events.append("start refused \(reference.text)")
        }
    }

    private func create(_ followUp: BoardFollowUp, repository: String) async -> BoardIssueReference? {
        let issue = BoardFollowUps.issue(followUp)
        guard let reference = try? await board.createIssue(repository: repository, title: issue.title, body: issue.body)
        else { return nil }
        // The issue exists either way; a failed park leaves it in „Eingang“ for the intake pass, never lost.
        _ = try? await BoardWorkflow(board: board).update(reference) {
            BoardFollowUps.parked($0, condition: followUp.condition)
        }
        return reference
    }

    private func fire(_ reference: BoardIssueReference) async -> Fire {
        let written: BoardItem
        do {
            written = try await BoardWorkflow(board: board).update(reference, BoardFollowUps.fired)
        } catch BoardPortError.notFound {
            return .gone
        } catch {
            return .failed
        }
        let ready = written.column == .bereit && written.binding == nil && !BoardFollowUps.waitsForCondition(written)
        return ready ? .ready : .gone
    }

    /// Takes the waiting label off, so the ticket is the lead's again; false on a board error (tried again).
    private func handBack(_ reference: BoardIssueReference) async -> Bool {
        do {
            _ = try await BoardWorkflow(board: board).update(reference, BoardFollowUps.released)
            return true
        } catch BoardPortError.notFound {
            return true
        } catch {
            return false
        }
    }
}
