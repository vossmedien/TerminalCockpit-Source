import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// The first request visibly provisions the lead; later messages use the bound native chat.
struct CockpitProjectLeadFirstRequestView: View {
    let projectID: ProjectID
    let receipt: NativeInstructionReceipt?
    let send: (String, UUID) async -> UserInstructionOutcome
    let deliveryState: (UUID) -> UserInstructionState?
    /// Keeps follow-up messages until the started lead is bound; they then go to it exactly once.
    let queue: (String, UUID) -> UserInstructionOutcome
    @State private var isSending = false
    @State private var didActivate = false
    @State private var pending: CockpitChatPendingMessage?
    @State private var notice: String?

    private var draft: CockpitChatDraft {
        CockpitChatDraftStore.draft(for: "project-lead-first|\(projectID)")
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(String(
                // swiftlint:disable:next line_length
                localized: "Der Projekt-Lead wird mit einem sichtbaren Startauftrag aktiviert. Direkte Nachrichten sind erst nach bestätigter Bindung verfügbar.",
                bundle: .main,
            ))
            .foregroundStyle(CockpitSignal.secondary).padding()
            Spacer(minLength: 24)
            if let notice {
                Text(notice).font(.caption).foregroundStyle(CockpitSignal.secondary).textSelection(.enabled).padding(8)
            }
            if let receipt, [.launching, .unknown].contains(receipt.launchState) {
                Text(CockpitProjectLeadHeader.contactStatus(receipt))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary).padding(8)
            } else if let pending {
                CockpitChatPendingDeliveryView(message: pending, read: deliveryState, activity: .idle) {
                    self.pending = nil
                }
            } else if let receipt {
                Text(CockpitProjectLeadHeader.contactStatus(receipt))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary).padding(8)
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text(composerStatus)
                    .font(.caption).foregroundStyle(CockpitSignal.secondary).padding(.horizontal, 12).padding(.top, 8)
                OrchestrationChatComposer(
                    draft: Binding(get: { draft.text }, set: { draft.text = $0 }),
                    isSending: isSending || !startIssued, dictation: nil, send: submit, recipient: "Projekt-Lead",
                ).disabled(!startIssued)
            }
        }
        .task { await activateOnOpen() }
    }

    /// Follow-ups queue only behind an issued start request, so the start stays the first message.
    private var startIssued: Bool {
        receipt != nil || pending != nil
    }

    private var composerStatus: String {
        guard startIssued else {
            return String(
                // swiftlint:disable:next line_length
                localized: "Der Startauftrag wird mit eigener Quittung verfolgt. Weitere Nachrichten bleiben bis zur nativen Bindung deaktiviert.",
                bundle: .main,
            )
        }
        let queued = CockpitProjectLeadPendingMessages.shared.messages(for: projectID).count
        let status = CockpitProjectLeadPendingMessages.startingNotice
        return queued == 0 ? status : status + " " + String(localized: "Vorgemerkt: \(queued)", bundle: .main)
    }

    private func submit(_ text: String) {
        guard startIssued, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if case let .failed(detail) = queue(text, UUID()) {
            notice = detail
            draft.text = draft.text.isEmpty ? text : text + "\n\n" + draft.text
        }
    }

    private func activateOnOpen() async {
        guard !didActivate, receipt == nil else { return }
        didActivate = true
        isSending = true
        defer { isSending = false }
        let text = ProjectLeadGoal.activationRequest
        let outcome = await send(text, UUID())
        if case let .failed(detail) = outcome {
            notice = detail
        } else {
            pending = CockpitChatPendingMessage(outcome: outcome, text: text)
        }
    }
}
