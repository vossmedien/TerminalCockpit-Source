import CockpitInboxFeature
import DesignSystem
import Foundation
import SwiftUI

struct CockpitChatPendingMessage {
    let receipt: UUID
    let text: String
    let initialState: UserInstructionState

    init?(outcome: UserInstructionOutcome, text: String) {
        switch outcome {
        case let .waitingForFreeInput(id): receipt = id; initialState = .waiting
        case let .awaitingAcceptance(id): receipt = id; initialState = .submitted
        case let .deliveryUnclear(id, _): receipt = id; initialState = .unknown
        case .delivered, .failed: return nil
        }
        self.text = text
    }
}

/// Existing activity changes and explicit checks update the local receipt; no polling starts.
struct CockpitChatPendingDeliveryView: View {
    let message: CockpitChatPendingMessage
    let read: (UUID) -> UserInstructionState?
    let activity: SidebarSessionActivity
    let delivered: () -> Void
    @State private var state: UserInstructionState?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: CockpitSpacing.small) {
                let current = state ?? message.initialState
                CockpitSignalRoleMark(deliveryRole(current), size: 12)
                Text(label(current)).font(.caption.weight(.semibold)).foregroundStyle(deliveryRole(current).text)
                Spacer()
                Button("Zustellung prüfen") { update() }.buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
            Text(message.text).font(.caption).foregroundStyle(CockpitSignal.paper).lineLimit(6).textSelection(.enabled)
        }.padding(.horizontal, 12).padding(.bottom, 6)
            .onAppear { update() }
            .onChange(of: activity) { update() }
    }

    private func update() {
        state = read(message.receipt) ?? message.initialState
        if state == .delivered {
            delivered()
        }
    }

    /// Waiting and open acceptance are work in progress; unclear needs a look; lost is an error.
    private func deliveryRole(_ state: UserInstructionState) -> CockpitSignal.Role {
        switch state {
        case .waiting, .submitted: .working
        case .delivered: .done
        case .unknown: .review
        case .dropped, .expired: .error
        }
    }

    private func label(_ state: UserInstructionState) -> String {
        switch state {
        case .waiting: String(localized: "Du · wartet auf freie Eingabe", bundle: .main)
        case .submitted: String(localized: "Du · native Annahme noch offen", bundle: .main)
        case .delivered: String(localized: "Du · zugestellt", bundle: .main)
        case .unknown: String(localized: "Du · Zustellung unklar", bundle: .main)
        case .dropped: String(localized: "Du · nicht zugestellt", bundle: .main)
        case .expired: String(localized: "Du · Frist abgelaufen, nicht zugestellt", bundle: .main)
        }
    }
}
