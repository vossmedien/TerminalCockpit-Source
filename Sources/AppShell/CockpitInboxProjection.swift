import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import CryptoKit
import Foundation
import InboxFeature
import Observation
import ReleaseChannelFeature

/// Projects already canonical Cockpit state into durable Inbox events; it owns no queue or source state.
@MainActor
@Observable
final class CockpitInboxProjection {
    let persistence: any InboxPersistence
    private var refreshID = UUID()
    var lastExpiryAt: Date?
    private(set) var error: String?
    private var dispositions: [String: InboxDisposition] = [:]
    private(set) var mirroredItems: [InboxItem] = []
    @ObservationIgnored var reconciledSessionBindings: [SessionID: CockpitInboxSessionBinding]?
    /// The input of the last complete pass. An unchanged input skips the store reads until the pass
    /// ages out (expiry is hours, so a minute is exact enough) or a write elsewhere invalidates it.
    @ObservationIgnored private var lastInput: (snapshot: CockpitInboxProjectionSnapshot, at: Date)?
    static let unchangedPassInterval: TimeInterval = 60

    init(persistence: any InboxPersistence) {
        self.persistence = persistence
    }

    /// Hygiene, a disposition or another writer changed the store; the next refresh reads it again.
    func invalidate() {
        lastInput = nil
        CockpitInboxWake.shared.signal()
    }

    func refresh(_ snapshot: CockpitInboxProjectionSnapshot, now: Date = Date()) async {
        guard !skipsUnchanged(snapshot, now: now) else { return }
        let request = UUID(); refreshID = request
        if error != nil {
            error = nil
        }
        guard await upsertCandidates(snapshot, request: request) else { return }
        do {
            try await expireInactiveNotifications(now: Date())
            try await retainAsyncReviews(snapshot.historicalAsyncReviews, isCurrent: { self.refreshID == request })
            guard refreshID == request, !Task.isCancelled else { return }
            // Async historical evidence is not a live answered/accepted receipt.
            try await resolveNativeQuestions(snapshot.resolvedQuestions.filter {
                !$0.occurrenceID.hasPrefix("codex-async-question|") || $0.isLiveAsync
            })
            // After the answers its history proves, so only the rest is retired without one.
            try await supersedeReboundQuestions(snapshot.sessionBindings, isCurrent: { self.refreshID == request })
            let (current, questions) = try await liveQuestionItems(snapshot)
            // A read/archive of an older phone entry must re-enter the bounded mirror after restart too.
            let recent = try await persistence.inboxPage(.init(filter: .all, limit: 200, sortOrder: .lastChanged))
            let history = try await retainAsyncInformation(
                recent.items, snapshot: snapshot, isCurrent: { self.refreshID == request },
            )
            // Open decisions come before history, so a large archive pass cannot push them off the phone.
            let decisions = try await persistence.inboxPage(.init(filter: .decisions, limit: 200)).items
            guard refreshID == request, !Task.isCancelled else { return }
            publish(dispositions: current, mirror: questions + decisions + history)
            lastInput = (snapshot, now)
        } catch {
            guard refreshID == request else { return }
            self.error = "Mitteilungen konnten nicht aktualisiert werden."
        }
    }

    func dispositionChanged(_ disposition: InboxDisposition) {
        invalidate()
        if dispositions[disposition.eventID] != nil {
            dispositions[disposition.eventID] = disposition
        }
        if let index = mirroredItems.firstIndex(where: { $0.id == disposition.eventID }) {
            mirroredItems[index] = .init(event: mirroredItems[index].event, disposition: disposition)
        }
    }

    func item(for question: CockpitInboxQuestionOccurrence) -> InboxItem? {
        mirroredItems.first { $0.id == Self.questionEventID(question) }
    }

    func suppressesAttention(for question: CockpitInboxQuestionOccurrence, at now: Date) -> Bool {
        if question.occurrenceID.hasPrefix("codex-async-question|"),
           let item = item(for: question), [.resolved, .superseded].contains(item.event.status) {
            return true
        }
        if let disposition = dispositions[Self.questionEventID(question)] {
            return disposition.suppressesAttention(at: now)
        }
        return error == nil
    }

    private func events(from snapshot: CockpitInboxProjectionSnapshot) -> [InboxEvent] {
        let questions = snapshot.unresolvedQuestions.map { questionEvent($0) }
        let decisions = (snapshot.orchestration?.journal ?? []).prefix(200).map { decisionEvent($0) }
        let packages = (snapshot.orchestration?.workPackages ?? []).prefix(200).map { packageEvent($0) }
        let receipts = snapshot.instructionReceipts.map { receiptEvent($0) }
        return questions + decisions + packages + receipts + snapshot.completions
    }

    private func questionEvent(_ value: CockpitInboxQuestionOccurrence) -> InboxEvent {
        event(
            id: Self.questionEventID(value), kind: .question, status: .waiting,
            title: "Rückfrage · " + value.sourceLabel,
            body: bounded(value.text), source: .init(
                label: value.sourceLabel, projectID: value.projectID, sessionID: value.sessionID,
                accountID: value.accountID, threadID: value.threadID, questionID: value.questionID,
                dialogKey: value.dialogKey,
            ), created: value.askedAt, updated: value.askedAt,
        )
    }

    static func questionEventID(_ value: CockpitInboxQuestionOccurrence) -> String {
        let occurrence = [
            value.provider,
            value.accountID?.rawValue.uuidString,
            value.sessionID.rawValue.uuidString,
            value.threadID,
            value.occurrenceID,
            value.dialogKey,
        ].map { $0 ?? "" }
        // Length-prefixing is unambiguous and keeps even long provider IDs inside the event-ID limit.
        let canonical = occurrence.map { "\($0.utf8.count):" + $0 }.joined()
        return "question|" + SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func decisionEvent(_ value: OrchestrationDecision) -> InboxEvent {
        let source = InboxSource(
            label: "Orchestrator", projectID: value.target.projectID, sessionID: value.target.sessionID,
            accountID: value.target.accountID, threadID: value.target.threadID,
        )
        return event(
            id: "decision|" + value.actionID.uuidString, kind: value.outcome == nil ? .decision : .result,
            status: decisionStatus(value.deliveryState),
            title: "Orchestrator · " + (value.actionKind?.rawValue ?? "Entscheidung"),
            body: bounded(value.outcome ?? value.reason), source: source, created: value.createdAt,
            updated: value.updatedAt,
        )
    }

    private func packageEvent(_ value: OrchestrationWorkPackage) -> InboxEvent {
        let source = InboxSource(
            label: "Arbeitspaket", projectID: value.owner.projectID, sessionID: value.owner.sessionID,
            accountID: value.owner.accountID, threadID: value.activeExecutionThreadID ?? value.owner.threadID,
            workPackageID: value.id,
        )
        let detail = value.statusReason ?? value.evidence.last?.summary ?? ""
        return event(
            id: "work-package|" + value.id.rawValue.uuidString, kind: .result, status: packageStatus(value.status),
            title: bounded(value.title, limit: 240), body: bounded(detail), source: source,
            created: value.createdAt, updated: value.updatedAt,
        )
    }

    private func receiptEvent(_ value: NativeInstructionReceipt) -> InboxEvent {
        let status: InboxEvent.Status = switch value.phase {
        case .waiting: .working
        case .sending, .submitted, .unknown: .unknown
        case .accepted, .resultSubmitted: .working
        case .verified: .resolved
        case .failed, .rejected: .failed
        }
        return event(
            id: "instruction|" + value.receiptID.uuidString, kind: .result, status: status, title: "Nutzeranweisung",
            body: receiptBody(value.phase), source: .init(
                label: "Nutzeranweisung", projectID: value.target.projectID, sessionID: value.target.sessionID,
                accountID: value.target.accountID, threadID: value.observedThreadID ?? value.target.threadID,
            ), created: value.queuedAt, updated: value.updatedAt,
        )
    }

    private func decisionStatus(_ state: OrchestrationDeliveryState) -> InboxEvent.Status {
        switch state {
        case .failed: .failed
        case .superseded, .cancelled: .superseded
        case .effective: .resolved
        case .notRequested: .informational
        case .unknown: .unknown
        default: .working
        }
    }

    private func packageStatus(_ state: OrchestrationWorkPackageStatus) -> InboxEvent.Status {
        switch state {
        case .waiting, .blocked: .waiting
        case .failed: .failed
        case .cancelled: .superseded
        case .verified: .resolved
        case .resultSubmitted, .integrated: .working
        case .unknown: .unknown
        default: .working
        }
    }

    private func receiptBody(_ state: NativeInstructionReceipt.Phase) -> String {
        switch state {
        case .waiting: "Wartet auf freie Eingabe."
        case .sending: "Versand begonnen; native Annahme noch offen."
        case .submitted: "Eingabe übermittelt; native Annahme noch offen."
        case .unknown: "Versand ungeklärt; keine automatische Wiederholung."
        case .accepted: "Vom nativen Agenten angenommen; Ergebnis noch offen."
        case .resultSubmitted: "Ergebnis vorgelegt; Abnahme noch offen."
        case .verified: "Ergebnis mit Abnahmebeleg bestätigt."
        case .rejected, .failed: "Nicht zugestellt oder abgelehnt."
        }
    }
}

private extension CockpitInboxProjection {
    func event(
        id: String, kind: InboxEvent.Kind, status: InboxEvent.Status, title: String, body: String,
        source: InboxSource, created: Date, updated: Date,
    ) -> InboxEvent {
        InboxEvent(
            id: id,
            kind: kind,
            status: status,
            title: title,
            body: body,
            source: source,
            createdAt: created,
            updatedAt: updated,
        )
    }

    func bounded(_ value: String, limit: Int = 1200) -> String {
        let text = String(value.prefix(limit))
        return value.count > limit ? text + "…" : text
    }
}

/// Pass bookkeeping; same file, so it may set the private observed state.
private extension CockpitInboxProjection {
    /// False when a newer pass took over or the write failed; the error is then already shown.
    func upsertCandidates(_ snapshot: CockpitInboxProjectionSnapshot, request: UUID) async -> Bool {
        for candidate in events(from: snapshot) {
            guard refreshID == request, !Task.isCancelled else { return false }
            do { try await upsertIfChanged(candidate) } catch {
                if refreshID == request {
                    self.error = "Mitteilungen konnten nicht aktualisiert werden."
                }
                return false
            }
        }
        return true
    }

    func liveQuestionItems(
        _ snapshot: CockpitInboxProjectionSnapshot,
    ) async throws -> ([String: InboxDisposition], [InboxItem]) {
        var current: [String: InboxDisposition] = [:]
        var questions: [InboxItem] = []
        for question in snapshot.questions {
            let id = Self.questionEventID(question)
            if let item = try await persistence.inboxItem(id: id) {
                current[id] = item.disposition
                questions.append(item)
            }
        }
        return (current, questions)
    }

    func skipsUnchanged(_ snapshot: CockpitInboxProjectionSnapshot, now: Date) -> Bool {
        guard let lastInput, lastInput.snapshot == snapshot else { return false }
        return (0 ..< Self.unchangedPassInterval).contains(now.timeIntervalSince(lastInput.at))
    }

    /// Assigns only real changes, so an unchanged pass wakes no observer.
    func publish(dispositions current: [String: InboxDisposition], mirror items: [InboxItem]) {
        if dispositions != current {
            dispositions = current
        }
        var mirroredIDs = Set<String>()
        let mirror = Array(items.filter { mirroredIDs.insert($0.id).inserted }.prefix(200))
        if mirror != mirroredItems {
            mirroredItems = mirror
        }
    }
}
