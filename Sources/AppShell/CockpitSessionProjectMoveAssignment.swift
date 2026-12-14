import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

@MainActor
enum CockpitSessionProjectMoveAssignment {
    static func digest(_ link: WorkerLink) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let fields = try [
            link.parent.rawValue.uuidString, link.delegationID, link.provider, link.worktree ?? "",
            String(link.startedAt.timeIntervalSinceReferenceDate), link.projectID?.rawValue.uuidString ?? "",
            link.branch ?? "", encoder.encode(link.contract).base64EncodedString(),
            link.handoff?.intentID ?? "", link.handoff?.goal ?? "",
        ]
        return hash(fields)
    }

    static func digest(_ worker: OrchestratorWorker, delegation: String) -> String {
        hash([
            delegation,
            worker.provider,
            worker.worktree,
            worker.branch ?? "",
            worker.tile?.uuidString ?? "",
            String(describing: worker.isChat),
            String(describing: worker.byOrchestrator),
            worker.handoff?.intentID ?? "",
            worker.handoff?.goal ?? "",
        ])
    }

    static func require(
        _ receipts: [SessionProjectMoveReceipt],
        launch: NativeInstructionReceipt,
        digest: String,
    ) throws {
        guard receipts.allSatisfy({ $0.sourceLaunchReceiptID == launch.receiptID && $0.sourceAssignmentSHA256 == digest
                && $0.sourceHandoffIntentID == launch.intentID }) else {
            throw SessionProjectMoveError.routingOwned
        }
    }

    static func digest(_ authority: CockpitSessionNoteAuthority, launch: NativeInstructionReceipt) throws -> String {
        var link = WorkerLink(
            parent: authority.source.sessionID,
            delegationID: authority.delegationID,
            provider: authority.launchPlan.providerIdentifier,
            worktree: authority.launchPlan.workingDirectory,
            startedAt: authority.startedAt,
        )
        link.projectID = launch.target.projectID; link.branch = authority.launchPlan.branch
        link.contract = authority.contract; link.handoff = authority.handoff
        return try digest(link)
    }

    private static func hash(_ fields: [String]) -> String {
        let text = (try? JSONEncoder().encode(fields).base64EncodedString()) ?? ""
        return CockpitRootView.nativeInstructionPayloadDigest(
            payloadIdentity: "session-project-move-assignment/v1",
            text: text,
        )
    }
}
