import CockpitInboxFeature
import Foundation

extension CockpitRootView {
    /// `cockpit_inbox_decisions` lists a question put off on the Mac with `snoozed_until`, under its inbox
    /// entry or its tile dialog. Additive: every other entry is written as before, without the field.
    func inboxSnoozes(_ entries: [InboxDecisionEntry], deadlines: [String: Date]) -> [InboxDecisionEntry] {
        guard !deadlines.isEmpty else { return entries }
        return entries.map { entry in
            var entry = entry
            entry.snoozedUntil = deadlines[entry.eventID]
            return entry
        }
    }

    func inboxSnoozeDeadlines(now: Date) -> [String: Date] {
        var until: [String: Date] = [:]
        for item in questionCenter.snoozed where item.until > now {
            if let occurrence = inboxQuestionOccurrence(item.question) {
                until[CockpitInboxProjection.questionEventID(occurrence)] = item.until
            }
            let tile = CockpitInboxTileDialog.eventPrefix + CockpitInboxTileDialog.Kind.question.rawValue + "|"
            until[tile + item.question.id] = item.until
        }
        return until
    }
}
