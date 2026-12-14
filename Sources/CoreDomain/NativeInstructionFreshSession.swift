import Foundation

public extension NativeInstructionReceipt {
    /// A worker's first brief still not taken in after its one redelivery may go, once, to a fresh session of
    /// the same tile: a new Claude process with a new conversation, so nothing the old one held (a paste stuck
    /// in its composer, a startup that never settled) stands in the way (TC#153). `recoveredFromRuntimeRevision`
    /// names the process it left; set, the brief has had its fresh session and a further loss is a failed start.
    var canRedeliverInFreshSession: Bool {
        launchPlan != nil && launchState == .bound && phase == .unknown
            && authorizationScope == "worker-handoff" && authorizationID == intentID
            && target.engineIdentifier == "claude" && target.threadID == nil && goalRequest == nil
            && nativeTurnID == nil && unsentRedeliveryAt != nil && recoveredFromRuntimeRevision == nil
            && observedRuntimeRevision?.isEmpty == false
    }

    /// Back to waiting, bound to the fresh process and its new conversation, with no trace of the old send.
    func redeliversInFreshSession(_ next: Self) -> Bool {
        guard canRedeliverInFreshSession, let revision = next.observedRuntimeRevision, !revision.isEmpty,
              let thread = next.observedThreadID, !thread.isEmpty else { return false }
        return next.phase == .waiting && next.launchState == .bound
            && next.recoveredFromRuntimeRevision == observedRuntimeRevision && revision != observedRuntimeRevision
            && thread != observedThreadID && next.nativeTurnID == nil && next.sendingAt == nil
            && next.baselineTurnIDs == nil && next.nativeTargetTurnID == nil
            && next.unsentRedeliveryAt == unsentRedeliveryAt
    }

    /// The receipt `redeliversInFreshSession` accepts, or nil when the fence refuses.
    func redeliveringInFreshSession(
        runtimeRevision: String, threadID: String, detail: String, at date: Date = .now,
    ) -> Self? {
        guard revision < Int.max else { return nil }
        var next = self
        next.phase = .waiting
        next.detail = detail
        next.updatedAt = max(date, updatedAt)
        next.sendingAt = nil
        next.baselineTurnIDs = nil
        next.nativeTargetTurnID = nil
        next.recoveredFromRuntimeRevision = observedRuntimeRevision
        next.observedRuntimeRevision = runtimeRevision
        next.observedThreadID = threadID
        next.revision = revision + 1
        return permitsReplacement(by: next) ? next : nil
    }
}
