import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature

/// What became of the user's own instruction for a session.
enum UserInstructionOutcome: Equatable {
    case delivered
    /// It waits in the session's input queue and goes in as the user's own words once the input is
    /// free: the agent still works, the user types in the tile or a dialog is open. `receipt` asks
    /// `instructionState` later whether it went in.
    case waitingForFreeInput(receipt: UUID)
    /// Input is being sent or has been submitted; keep watching for native acceptance.
    case awaitingAcceptance(receipt: UUID)
    /// Not typed and not queued; `detail` says why, in the user's words.
    case failed(detail: String)
    case deliveryUnclear(receipt: UUID, detail: String)

    /// For the iPhone's delivery line.
    static var waitingDetail: String {
        String(
            localized: "Wartet auf freie Eingabe: Die Session arbeitet noch; die Nachricht folgt, sobald sie frei ist.",
            bundle: .main,
        )
    }

    static var acceptanceDetail: String {
        String(localized: "In Warteschlange; native Annahme noch offen.", bundle: .main)
    }

    @MainActor
    init(receipt: NativeInstructionReceipt) {
        switch receipt.phase {
        case .accepted, .resultSubmitted, .verified:
            self = .delivered
        case .waiting:
            self = .waitingForFreeInput(receipt: receipt.receiptID)
        case .sending, .submitted:
            self = .awaitingAcceptance(receipt: receipt.receiptID)
        case .unknown:
            self = .deliveryUnclear(
                receipt: receipt.receiptID,
                detail: receipt.detail ?? CockpitRootView.deliveryUnclear,
            )
        case .failed, .rejected:
            self = .failed(detail: receipt.detail ?? "Die Eingabe wurde nicht begonnen.")
        }
    }
}

extension CockpitRootView {
    /// The user's instruction enters the existing queue under a stable intent ID. A queued
    /// admission, a transport submission and actual native acceptance are distinct outcomes.
    func instructAsUser(
        _ text: String, into session: WorkspaceSession, intentID: UUID = UUID(),
    ) async -> UserInstructionOutcome {
        guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else {
            return .failed(detail: String(localized: "Die Session läuft nicht mehr.", bundle: .main))
        }
        let receipt = await enqueueNativeInstruction(
            intentID: intentID.uuidString, payloadIdentity: "user-instruction", text: text, into: session,
        )
        if receipt.phase == .waiting {
            deliverQueuedInputs(explicitTarget: session.id)
        }
        return .init(receipt: receipt)
    }

    /// What became of an instruction `instructAsUser` queued: nil for an unknown or expired receipt.
    /// One whose session left the Cockpit leaves the queue and counts as dropped, never as typed; a
    /// lost worker about to start again in a new tile keeps it (`awaitsWorkerRelaunch`).
    func instructionState(_ receipt: UUID) -> UserInstructionState? {
        if let native = NativeInstructionJournal.shared.records.values
            .first(where: { $0.receipt.receiptID == receipt }) {
            return Self.nativeInstructionState(native.receipt.phase)
        }
        let links = CockpitWorkerLinks.shared
        let current = CockpitInstructionReceipts.state(of: receipt, queued: links.inputs)
        guard let current, current.state == .waiting,
              !allWorkspaceSessions.contains(where: { $0.id == current.session }),
              !awaitsWorkerRelaunch(current.session)
        else { return current?.state }
        for text in links.inputs[current.session] ?? []
            where CockpitInstructionReceipts.isWaiting(text, in: current.session) {
            links.removeInput(text, for: current.session)
        }
        return CockpitInstructionReceipts.state(of: receipt, queued: links.inputs)?.state
    }

    static func nativeInstructionState(_ phase: NativeInstructionReceipt.Phase) -> UserInstructionState {
        switch phase {
        case .waiting: .waiting
        case .sending, .submitted: .submitted
        case .unknown: .unknown
        case .accepted, .resultSubmitted, .verified: .delivered
        case .failed, .rejected: .dropped
        }
    }
}
