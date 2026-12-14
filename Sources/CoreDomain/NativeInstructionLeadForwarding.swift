import Foundation

public extension NativeInstructionReceipt {
    /// One closed step only: only from `waiting`, only into another lead of the same project, and
    /// only while no byte left. The intent keeps its receipt, body, authority, target and old lead;
    /// only the phase, the detail and the destination are new.
    func forwardsToCurrentLead(_ next: Self) -> Bool {
        guard phase == .waiting, next.phase == .rejected, forwardedTo == nil,
              let destination = next.forwardedTo, let old = projectLead,
              old.projectID == destination.projectID, old.id != destination.id,
              old.sessionID != destination.sessionID,
              next.projectLead == old, target == next.target,
              sendingAt == nil, baselineTurnIDs == nil, nativeTargetTurnID == nil,
              nativeTurnID == nil, observedThreadID == nil, goalObservation == nil,
              launchPlan == nil, unsentRedeliveryAt == nil,
              next.observedRuntimeRevision == nil, next.recoveredFromRuntimeRevision == nil,
              detail != next.detail else { return false }
        return true
    }
}
