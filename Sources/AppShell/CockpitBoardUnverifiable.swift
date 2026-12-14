import AutomationDomain
import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import InboxFeature
import MacIntegration
import Observation
import OrchestrationFeature

/// One progress entry per ticket and source revision, plus live direct-answer states (TC#259, TC#289).
@MainActor @Observable
final class CockpitBoardUnverifiable {
    static let shared = CockpitBoardUnverifiable()
    private nonisolated static let key = "board-review-unverifiable"
    typealias Progress = [String: BoardReviewUnverifiable.Progress]
    struct State {
        var progress: Progress?
        var dirty = false, loading = false
        var publishedEventIDs = Set<String>(), watchedIntents = Set<String>()
        var activeRequestIDs: [String: String] = [:]
        var hydrationTask: Task<Void, Never>?
    }

    var deliveryStates: [String: InboxDirectAnswerStatus] = [:]
    @ObservationIgnored var state = State()

    func load() async -> Bool {
        guard state.progress == nil else { return true }
        state.progress = await Task.detached(priority: .utility) {
            switch CockpitStateStore.standard.read(Self.key) {
            case .missing: Progress()
            case let .data(data): try? JSONDecoder().decode(Progress.self, from: data)
            case .unreadable: nil
            }
        }.value
        if state.progress == nil {
            CockpitOrchestrationLog.logger.error("board review: could not read unverifiable verdict progress")
        }
        return state.progress != nil
    }

    func actions(for verdicts: [BoardReviewUnverifiable.Verdict], key: String) -> [BoardReviewUnverifiable.Action] {
        BoardReviewUnverifiable.actions(for: verdicts, after: state.progress?[key])
    }

    func record(_ step: BoardReviewUnverifiable.Progress, key: String) async {
        state.progress?[key] = step; state.dirty = true; await flush()
        if step == .askedUser {
            state.publishedEventIDs.insert(key); CockpitInboxWake.shared.signal()
        }
    }

    /// Submits a Mac Inbox-card click through `InboxDecisionDesk`, the same queue iPhone and MCP use (TC#289).
    func submitUserAnswer(
        for item: InboxItem, option: String, desk: InboxDecisionDesk = InboxDecisionDesk(inbox: .standard),
    ) {
        guard item.event.status != .resolved, deliveryStates[item.id]?.isDelivering != true else { return }
        let requestID = UUID().uuidString.lowercased()
        guard let request = try? InboxActionRequest(
            id: requestID, eventID: item.id, action: .answer, text: option,
            eventRevision: item.event.revision, caller: "user",
        )
        else { deliveryStates[item.id] = .failed(reason: InboxDecisionDeskError.invalid.localizedDescription); return }
        deliveryStates[item.id] = .delivering(option: option); state.activeRequestIDs[item.id] = requestID
        Task { @MainActor [weak self] in
            do {
                _ = try await Task.detached(priority: .utility) { try desk.submit(request) }.value
                CockpitInboxWake.shared.signal()
            } catch {
                guard self?.state.activeRequestIDs[item.id] == requestID else { return }
                self?.deliveryStates[item.id] = .failed(reason: error.localizedDescription)
                self?.state.activeRequestIDs.removeValue(forKey: item.id)
            }
        }
    }

    func recordAnnouncement(
        eventID: String, requestID: String, option: String, announcement: CockpitInboxAnswerQueue.Announcement,
    ) {
        guard deliveryStates[eventID]?.isDelivered != true,
              state.activeRequestIDs[eventID].map({ $0 == requestID }) ?? true else { return }
        switch announcement {
        case .waiting, .kept:
            deliveryStates[eventID] = .delivering(option: option); state.activeRequestIDs[eventID] = requestID
        case .delivered:
            deliveryStates[eventID] = .delivered(option: option); state.activeRequestIDs.removeValue(forKey: eventID)
        case let .failed(reason), let .unconfirmed(reason):
            deliveryStates[eventID] = .failed(reason: reason); state.activeRequestIDs.removeValue(forKey: eventID)
        }
    }

    func watchJournalIntent(_ intent: String, initial: Bool = true) {
        guard !initial || state.watchedIntents.insert(intent).inserted else { return }
        let phase = withObservationTracking {
            NativeInstructionJournal.shared.records[intent]?.receipt.phase
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, state.watchedIntents.contains(intent) else { return }
                watchJournalIntent(intent, initial: false)
            }
        }
        guard let phase, [.waiting, .sending, .submitted].contains(phase) else {
            state.watchedIntents.remove(intent)
            if phase != nil {
                CockpitInboxWake.shared.signal()
            }
            return
        }
    }

    func resetForTests() {
        state.hydrationTask?.cancel(); deliveryStates = [:]; state = State()
    }

    func flush() async {
        guard state.dirty, let progress = state.progress else { return }
        let written = await Task.detached(priority: .utility) {
            (try? JSONEncoder().encode(progress)).map { CockpitStateStore.standard.write($0, for: Self.key) } ?? false
        }.value
        state.dirty = !written
        if !written {
            CockpitOrchestrationLog.logger.error("board review: could not save unverifiable verdict progress")
        }
    }
}

extension CockpitRootView {
    /// Only completed ticket-only verdicts from the item's own project count.
    func handleUnverifiableBoardReviews(items: [BoardItem], projects: [CockpitBoardProject]) async {
        let receipts = await Task.detached(priority: .utility) {
            CockpitBoardLeadDecisions.receipts(in: .standard).filter {
                $0.phase == .done && $0.request.action == .leadDecision
                    && $0.request.leadDecision?.isTicketVerdict == true
            }
        }.value
        guard !receipts.isEmpty, await CockpitBoardUnverifiable.shared.load() else { return }
        await CockpitBoardUnverifiable.shared.flush()
        let callers = Dictionary(allWorkspaceSessions.map {
            ("session:" + $0.id.rawValue.uuidString.lowercased(), $0.projectID)
        }, uniquingKeysWith: { first, _ in first })
        let open = Set(items.filter { !$0.column.isDone }.map { $0.reference.text.lowercased() })
        for project in projects {
            let decisions = receipts.filter { callers[$0.request.caller.lowercased()] == project.project.id }
            for (issue, requests) in Dictionary(grouping: decisions, by: { $0.request.leadDecision?.boardIssue }) {
                guard let issue, project.aliases.contains(where: {
                    open.contains(BoardIssueReference(repository: $0, number: issue).text.lowercased())
                }) else { continue }
                let ticket = BoardIssueReference(repository: project.repository, number: issue)
                let byRevision = Dictionary(grouping: requests, by: { $0.request.leadDecision?.sourceRevision })
                for (revision, attempts) in byRevision where revision != nil {
                    await applyUnverifiableBoardReview(
                        ticket: ticket, revision: revision ?? "", attempts: attempts, projectID: project.project.id,
                    )
                }
            }
        }
    }

    private func applyUnverifiableBoardReview(
        ticket: BoardIssueReference, revision: String, attempts: [InboxActionReceipt], projectID: ProjectID,
    ) async {
        let entries: [BoardReviewUnverifiable.Entry] = attempts.compactMap { receipt in
            guard let attempt = receipt.request.leadDecision,
                  attempt.outcome != .externalDeliveryGate else { return nil }
            let verdict: BoardReviewUnverifiable.Verdict = attempt.outcome == .accepted
                ? .accepted : .changesRequested(attempt.evidence)
            let req = receipt.request
            return .init(id: req.id, createdAt: req.createdAt, sequence: receipt.sequence, verdict: verdict)
        }
        let ledger = CockpitBoardUnverifiable.shared
        let key = BoardReviewUnverifiable.inboxID(for: ticket, revision: revision)
        for action in ledger.actions(for: BoardReviewUnverifiable.chronological(entries), key: key) {
            guard !CockpitGlobalStopPolicy.shared.isStopped else { return }
            switch action {
            case let .requestReproduction(reason):
                let msg = BoardReviewUnverifiable.leadMessage(for: ticket, revision: revision, reason: reason)
                guard await wakeBoardIntakeLead(repository: ticket.repository, text: msg) else { return }
                await ledger.record(.requestedReproduction, key: key)
            case let .askUser(reason):
                let msg = BoardReviewUnverifiable.userMessage(for: ticket, revision: revision, reason: reason)
                guard await publishUnverifiableBoardReview(id: key, text: msg, ticket: ticket, projectID: projectID)
                else { return }
                await ledger.record(.askedUser, key: key)
            }
        }
    }

    private func publishUnverifiableBoardReview(
        id: String, text: String, ticket: BoardIssueReference, projectID: ProjectID,
    ) async -> Bool {
        guard let automation else { return false }
        let inbox = automation.inboxProjection
        do {
            guard try await inbox.persistence.inboxItem(id: id) == nil else {
                CockpitBoardUnverifiable.shared.notePublished(id); return true
            }
            guard let binding = orchestration?.projectLead(for: projectID),
                  let lead = projectLeadSession(binding) else { return false }
            let event = InboxEvent(
                id: id, kind: .decision, status: .waiting, title: "\(ticket.text) · nicht prüfbar",
                body: text, source: .init(label: ticket.repository, projectID: projectID, sessionID: lead.id),
            )
            try await inbox.persistence.upsertInboxEvent(event, expectedRevision: nil)
            CockpitBoardUnverifiable.shared.notePublished(id)
            inbox.invalidate(); await automation.inbox.refresh()
            CockpitOrchestrationLog.logger.notice("board review: unverifiable verdict inbox \(id, privacy: .public)")
            return true
        } catch {
            CockpitOrchestrationLog.logger.error("board review: could not publish unverifiable verdict decision")
            return false
        }
    }

    func inboxSourceSession(_ event: InboxEvent, stored: WorkspaceSession?) -> WorkspaceSession? {
        let lead = event.source.projectID.flatMap { orchestration?.projectLead(for: $0) }.flatMap(projectLeadSession)
        return BoardReviewUnverifiable.source(of: event.id, currentLead: lead, stored: stored)
    }

    func inboxAnswerSession(_ event: InboxEvent) -> WorkspaceSession? {
        let stored = event.source.sessionID.flatMap { id in workspaceSessions.first { $0.id == id } }
        return inboxSourceSession(event, stored: stored)
    }

    func attemptUnverifiableInboxAnswer(_ request: InboxActionRequest, item: InboxItem) async -> InboxAnswerAttempt? {
        guard let validated = BoardReviewUnverifiable.validateAnswer(
            eventID: item.id, title: item.event.title, text: request.text,
        ) else { return nil }
        guard BoardReviewUnverifiable.callerAllowed(request.caller, externalAllowed: ExternalAgentControlSetting.isOn)
        else { return .failed("Keine Berechtigung für diese Mitteilung.") }
        guard item.event.status != .resolved else { return .failed("Diese Entscheidung wurde bereits beantwortet.") }
        await CockpitBoardUnverifiable.shared.ensurePendingHydrated().value
        guard CockpitBoardUnverifiable.shared.state.activeRequestIDs[item.id].map({ $0 == request.id }) ?? true
        else { return .failed("Eine Antwort für diese Entscheidung wird bereits übergeben.") }
        let message: String
        switch validated {
        case let .valid(_, _, text): message = text
        case let .invalid(reason): return .failed(reason)
        }
        let binding = item.event.source.projectID.flatMap { orchestration?.projectLead(for: $0) }
        let stored = item.event.source.sessionID.flatMap { id in workspaceSessions.first { $0.id == id } }
        guard let lead = BoardReviewUnverifiable.answerTarget(
            of: item.id, hasLeadBinding: binding != nil, currentLead: binding.flatMap(projectLeadSession),
            stored: stored,
        ) else { return .failed("Der aktuelle Projektlead ist derzeit nicht geöffnet.") }
        return await enqueueUnverifiableAnswer(request, message: message, lead: lead, binding: binding)
    }

    private func enqueueUnverifiableAnswer(
        _ request: InboxActionRequest, message: String, lead: WorkspaceSession, binding: ProjectLeadBinding?,
    ) async -> InboxAnswerAttempt {
        let intent = Self.inboxAnswerIntent(request.id)
        let text = SessionInputSender.cockpit.typed(message, claude: lead.isClaudeSession)
        var proposed = await makeNativeInstructionReceipt(
            intentID: intent, payloadIdentity: request.id, text: text, into: lead,
            authorizationID: binding?.id.uuidString, authorizationScope: ProjectLeadBinding.instructionScope,
        )
        proposed.projectLead = binding
        let receipt = await enqueueNativeInstruction(proposed, text: text, sender: .cockpit)
        if receipt.phase == .waiting {
            deliverQueuedInputs()
        }
        guard ![.rejected, .failed].contains(receipt.phase) else {
            return .failed(receipt.detail ?? "Die Mitteilung wurde nicht angenommen.")
        }
        guard NativeInstructionJournal.shared.records[intent] != nil else {
            return .notReady(receipt.detail ?? "Die Mitteilung konnte nicht eingereiht werden.")
        }
        CockpitBoardUnverifiable.shared.watchJournalIntent(intent)
        return .noteQueued(intentID: intent, questionOpen: true)
    }

    func handleUnverifiableInboxAnswerAnnouncement(
        _ request: InboxActionRequest, _ announcement: CockpitInboxAnswerQueue.Announcement,
    ) async {
        guard BoardReviewUnverifiable.isInboxEvent(request.eventID) else { return }
        CockpitBoardUnverifiable.shared.recordAnnouncement(
            eventID: request.eventID, requestID: request.id, option: request.text ?? "", announcement: announcement,
        )
        guard case .delivered = announcement, let automation else { return }
        let store = automation.inboxProjection.persistence
        for attempt in 0 ..< 2 {
            do {
                guard let current = try await store.inboxItem(id: request.eventID),
                      current.event.status != .resolved, current.event.revision < Int.max else { return }
                var resolved = current.event; resolved.status = .resolved
                resolved.updatedAt = Date(); resolved.revision += 1
                try await store.upsertInboxEvent(resolved, expectedRevision: current.event.revision)
                automation.inboxProjection.invalidate(); await automation.inbox.refresh(); return
            } catch AutomationStoreError.revisionConflict where attempt == 0 {
                continue
            } catch {
                CockpitOrchestrationLog.logger.error("board review: could not resolve unverifiable inbox decision")
                return
            }
        }
    }
}
