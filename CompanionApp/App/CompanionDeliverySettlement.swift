import CompanionAPI
import Foundation

@MainActor
extension CompanionCommands {
    /// After every complete sync: keeps each verdict once it arrives, so it cannot flip back, and
    /// tells the user of a refusal or an unclear delivery, also in the background when a push of the
    /// alerts zone woke the app. Returns once the notes are posted or removed: a push's completion
    /// handler waits for it.
    ///
    /// Not before this launch's first refresh: the mirror is then the cache, its heartbeat old, and
    /// every open delivery read as "Mac offline", a note that also held back the real refusal.
    func settleDeliveries(now: Date = Date()) async {
        guard sync.lastRefresh != nil else { return }
        var changed = false
        var notes: [@MainActor () async -> Void] = []
        for index in deliveries.indices where !deliveries[index].dismissed {
            changed = settle(index, now: now, notes: &notes) || changed
        }
        if changed {
            saveDeliveries()
        }
        for note in notes {
            await note()
        }
    }

    private func settle(_ index: Int, now: Date, notes: inout [@MainActor () async -> Void]) -> Bool {
        var delivery = deliveries[index]
        var changed = false
        // An answer sent before its question reached this phone learns its instance now.
        if delivery.questionAskedAt == nil, let id = delivery.command.questionID,
           let question = sync.questions[id], question.askedAt <= delivery.command.createdAt {
            delivery.questionAskedAt = question.askedAt
            changed = true
        }
        let question = openQuestion(of: delivery)
        // A first verdict, or the final one after "wartet auf freie Eingabe".
        if delivery.verdict == nil || delivery.verdict?.awaitsReconciliation == true,
           let verdict = currentVerdict(of: delivery),
           verdict != delivery.verdict {
            delivery.verdict = verdict
            changed = true
            if verdict.waiting != true {
                delivery.settledAt = now
                verdictEvent = .init(id: delivery.id, delivered: verdict.executed)
                // A note posted before the verdict ("nichts zurückgemeldet", "offline") gives way to it.
                if delivery.notified == true {
                    delivery.notified = nil
                    notes.append { [id = delivery.id] in await Self.clearUnsentNotice(for: id) }
                }
            }
            if verdict.executed {
                notes.append { [id = delivery.id] in await Self.clearUnsentNotice(for: id) }
                if let id = delivery.command.questionID, !isTick(delivery, on: question) {
                    notes.append { await CompanionSync.removeNotifications(forQuestion: id) }
                }
            }
        }
        changed = recordFailureNotice(&delivery, question: question, now: now, notes: &notes) || changed
        if changed {
            deliveries[index] = delivery
        }
        return changed
    }

    private func recordFailureNotice(
        _ delivery: inout TrackedDelivery, question: CompanionQuestion?, now: Date,
        notes: inout [@MainActor () async -> Void],
    ) -> Bool {
        var returnValue = false
        let state = state(of: delivery, now: now)
        if delivery.command.questionID != nil, question == nil,
           delivery.uploadNeverStarted != true, state.isFailure {
            // Its question was closed meanwhile: nothing left to do, and no note about it.
            delivery.dismissed = true
            returnValue = true
            notes.append { [id = delivery.id] in await Self.clearUnsentNotice(for: id) }
        } else if delivery.notified != true, state.isFailure || state.isUnclear {
            delivery.notified = true
            delivery.settledAt = delivery.settledAt ?? now
            returnValue = true
            let reason: String = switch state {
            case let .failed(text, _), let .unclear(text): text
            default: ""
            }
            let title = state.isUnclear
                ? String(localized: "Zustellung unklar: \(delivery.label)")
                : String(localized: "Nicht zugestellt: \(delivery.label)")
            notes.append { [id = delivery.id] in await Self.notifyUnsent(id, title: title, reason: reason) }
        }
        return returnValue
    }
}
