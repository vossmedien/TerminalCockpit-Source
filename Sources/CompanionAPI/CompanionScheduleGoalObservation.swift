import Foundation

public extension CompanionScheduleRunSnapshot {
    /// A matching cached native goal, never inferred from a start receipt or parent chat.
    func observedGoal(
        in session: CompanionSessionSnapshot?, now: Date = Date(),
    ) -> CompanionNativeWorkSnapshot? {
        guard let session, let original = launchedSession, let current = session.binding,
              original.sessionID == session.sessionID, original.matches(current, now: now),
              let requestedGoal, !requestedGoal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              requestedGoal.unicodeScalars.count <= 4000,
              let requestedGoalDigest, CompanionSessionBinding.validText(requestedGoalDigest, maximum: 512),
              let receiptID, CompanionSessionBinding.validText(receiptID, maximum: 512),
              let intentID, CompanionSessionBinding.validText(intentID, maximum: 512),
              let launchPhase, ["accepted", "resultSubmitted", "verified"].contains(launchPhase),
              let launchStartedAt, launchStartedAt.timeIntervalSince1970.isFinite,
              let observedGoalID, CompanionSessionBinding.validText(observedGoalID, maximum: 512),
              let observedGoalCreatedAt, observedGoalCreatedAt.timeIntervalSince1970.isFinite,
              observedGoalCreatedAt.timeIntervalSince1970 >= launchStartedAt.timeIntervalSince1970.rounded(.down),
              let work = session.nativeWork, work.goalWasRead == true,
              work.goalID == observedGoalID, work.goalCreatedAt == observedGoalCreatedAt,
              work.goalObjective == requestedGoal,
              [work.source, work.revision].allSatisfy({ CompanionSessionBinding.validText($0, maximum: 512) }),
              work.observedAt.timeIntervalSince1970.isFinite,
              observedGoalCreatedAt <= work.observedAt.addingTimeInterval(60),
              work.observedAt <= now.addingTimeInterval(60),
              now.timeIntervalSince(work.observedAt) <= CompanionNativeWorkSnapshot.currentFor
        else { return nil }
        return work
    }
}
