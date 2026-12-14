import AutomationDomain
import BoardFeature
import CockpitInboxFeature
import Foundation

extension CockpitRootView {
    func unpublishedEligibility(
        _ facts: InboxDeskFacts, heldByYolo: Set<String>, latch: CockpitScopeStopLatch,
        requiresAnswerableQuestions: Bool, snoozeDeadlines: [String: Date],
    ) -> CockpitQuestionShortIDs.UnpublishedEligibility {
        CockpitQuestionShortIDs.UnpublishedEligibility(
            answerableQuestionEventIDs: Set(facts.options.keys), yoloHeldEventIDs: heldByYolo,
            stoppedProjectIDs: latch.loadFailed ? [] : latch.state.projects,
            stoppedSessionIDs: latch.loadFailed ? [] : latch.state.sessions,
            requiresAnswerableQuestions: requiresAnswerableQuestions, presentationSnoozedUntil: snoozeDeadlines,
        )
    }

    /// The desk's questions by inbox event ID: the same questions the answer path looks up, so an offered
    /// option is one it takes. `owed` holds those no session waits on any more (`CockpitQuestionCenter.owed`).
    /// Unverifiable board-review decisions (`BoardReviewUnverifiable.inboxID`) carry their two fixed options
    /// without storing them on `InboxEvent` (TC#289).
    static func inboxDeskFacts(
        _ center: CockpitQuestionCenter,
        unverifiableEventIDs: [String]? = nil,
        eventID: (CockpitQuestion) -> String?,
    ) -> (options: [String: [String]], bodies: [String: String], owed: Set<String>) {
        var options: [String: [String]] = [:], bodies: [String: String] = [:], owed: Set<String> = []
        let owedQuestions = Set(center.owed.map(\.id))
        for question in center.desk {
            guard let id = eventID(question) else { continue }
            options[id] = question.answerOptions
            bodies[id] = question.severalQuestionsBody
            if owedQuestions.contains(question.id) {
                owed.insert(id)
            }
        }
        let unverifiable = unverifiableEventIDs ?? CockpitBoardUnverifiable.shared.askedUserEventIDs()
        for id in unverifiable {
            let choices = BoardReviewUnverifiable.options(for: id)
            if !choices.isEmpty {
                options[id] = choices
            }
        }
        return (options, bodies, owed)
    }
}

extension CockpitBoardUnverifiable {
    func notePublished(_ id: String) {
        guard BoardReviewUnverifiable.isInboxEvent(id) else { return }
        state.publishedEventIDs.insert(id)
    }

    /// Registers open unverifiable Inbox items from SQLite before `publishInboxDecisions` and hydrates any
    /// still-pending answer receipts after a restart (TC#289).
    func prepareInboxPass(mirrored: [InboxItem], desk: InboxDecisionDesk = InboxDecisionDesk(inbox: .standard)) {
        for item in mirrored where item.event.status != .resolved && BoardReviewUnverifiable.isInboxEvent(item.id) {
            state.publishedEventIDs.insert(item.id)
        }
        ensurePendingHydrated(desk: desk)
    }

    @discardableResult
    func ensurePendingHydrated(desk: InboxDecisionDesk = InboxDecisionDesk(inbox: .standard)) -> Task<Void, Never> {
        if let task = state.hydrationTask {
            return task
        }
        let task = Task { @MainActor [weak self] in
            let notes = await Task.detached(priority: .utility) { desk.noteTracking() }.value
            self?.hydratePendingAnswers(from: notes)
        }
        state.hydrationTask = task
        return task
    }

    func hydratePendingAnswers(from notes: [InboxActionReceipt]) {
        for receipt in notes where BoardReviewUnverifiable.isInboxEvent(receipt.request.eventID) {
            let id = receipt.request.eventID
            guard deliveryStates[id]?.isDelivered != true else { continue }
            if state.activeRequestIDs[id] == nil {
                deliveryStates[id] = .delivering(option: receipt.request.text ?? "")
                state.activeRequestIDs[id] = receipt.request.id
            }
            if let intent = receipt.delivery?.noteIntentID {
                watchJournalIntent(intent)
            }
        }
    }

    func askedUserEventIDs() -> [String] {
        if state.progress == nil, !state.loading {
            state.loading = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                let loaded = await load()
                state.loading = false
                if loaded, state.progress?.values.contains(.askedUser) == true {
                    CockpitInboxWake.shared.signal()
                }
            }
        }
        let persisted = (state.progress ?? [:]).compactMap { $0.value == .askedUser ? $0.key : nil }
        return state.publishedEventIDs.union(persisted).sorted()
    }
}
