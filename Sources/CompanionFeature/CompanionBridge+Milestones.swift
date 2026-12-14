import CompanionAPI
import Foundation

public extension CompanionBridge {
    /// One push to the iPhone, written once; the sweep removes the record after its lifetime.
    func publishMilestone(_ milestone: CompanionMilestone, level: CompanionAccessLevel) async {
        guard level != .off, isPrepared, !isDisconnecting,
              let item = try? CompanionEnvelope.encode(milestone, updatedAt: milestone.at)
        else { return }
        do {
            logAlertPublish([item], event: "attempt")
            try await transport.save([item])
            logAlertPublish([item], event: "saved")
        } catch {
            // The next milestone tries again; a lost one is no open question.
            logAlertPublish([item], event: "failed")
        }
    }

    /// Removes a push the user took note of on the Mac; the iPhone drops a notice whose record is gone.
    func withdrawMilestone(_ milestoneID: String) async {
        let record = "\(CompanionMilestone.kind.rawValue).\(milestoneID)"
        guard isPrepared, !isDisconnecting else { return }
        // Unremoved, the record still goes after its lifetime (`orphans`).
        try? await transport.delete(recordNames: [record], in: CompanionMilestone.kind.zone)
    }
}
