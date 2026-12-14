import CoreDomain
import CryptoKit
import Foundation

/// A derived action slot belongs to one occurrence, independently of its generated text.
public enum ScheduledOrchestratorInstruction {
    public static let authorizationScope = "scheduled-orchestrator-input"

    public static func requestID(for run: ScheduledRun) -> UUID {
        let bytes = Array(SHA256.hash(data: Data(("scheduled-orchestrator/v1|" + run.id).utf8)).prefix(16))
        return UUID(uuid: (
            bytes[0],
            bytes[1],
            bytes[2],
            bytes[3],
            bytes[4],
            bytes[5],
            bytes[6],
            bytes[7],
            bytes[8],
            bytes[9],
            bytes[10],
            bytes[11],
            bytes[12],
            bytes[13],
            bytes[14],
            bytes[15],
        ))
    }

    public static func resumeRequestID(for run: ScheduledRun, index: Int) -> UUID {
        ScheduledGoalResumeGrant.resumeRequestID(parentRequestID: requestID(for: run), actionIndex: index)
    }

    public static func intentID(for run: ScheduledRun, index: Int) -> String {
        "scheduled-orchestrator-action/v1|\(requestID(for: run).uuidString)|\(index)"
    }

    public static func owns(_ receipt: NativeInstructionReceipt, run: ScheduledRun) -> Bool {
        let workerPrefix = receipt.launchPlan == nil ? "" : "worker-handoff:"
        let prefix = workerPrefix + "scheduled-orchestrator-action/v1|\(requestID(for: run).uuidString)|"
        guard receipt.authorizationScope == authorizationScope, receipt.authorizationID == run.id,
              receipt.intentID.hasPrefix(prefix), let index = Int(receipt.intentID.dropFirst(prefix.count)),
              index >= 0, receipt.intentID == workerPrefix + intentID(for: run, index: index),
              receipt.launchPlan.map({ $0.handoffID == receipt.intentID }) ?? true,
              receipt.queuedAt >= run.claimedAt,
              receipt.queuedAt <= run.claimedAt.addingTimeInterval(Double(run.actionSnapshot.deliveryWindowSeconds)),
              case let .orchestrator(projectID) = run.actionSnapshot.target,
              projectID == nil || projectID == receipt.target.projectID else { return false }
        return true
    }

    /// A submitted parent response does not finish its already persisted child instruction.
    public static func permitsExecution(_ receipt: NativeInstructionReceipt, run: ScheduledRun) -> Bool {
        guard owns(receipt, run: run), [.waiting, .sending].contains(receipt.phase) else { return false }
        if run.status == .sending {
            return true
        }
        return [.queued, .accepted, .working, .resultSubmitted, .deliveryUnknown].contains(run.status)
            && run.receiptID == requestID(for: run).uuidString
    }
}
