import CockpitInboxFeature
import CodexAPI
import CoreDomain
import DesignSystem
import SwiftUI

/// An answer belongs to the accepted native turn; a busy-turn reply can cover several inputs.
struct CockpitProjectLeadReplyView: View {
    let receipt: NativeInstructionReceipt?
    let activity: SidebarSessionActivity
    let read: (NativeInstructionReceipt) async throws -> CodexNativeTurnResult?
    @State private var result: CodexNativeTurnResult?
    @State private var readTask: Task<Void, Never>?
    @State private var reading = false
    @State private var notice: String?
    @State private var showsDetails = false

    var body: some View {
        if let receipt {
            DisclosureGroup(isExpanded: $showsDetails) {
                if let response = result?.response, response.coverage == .explicitFinal {
                    Text(response.text).foregroundStyle(CockpitSignal.paper).textSelection(.enabled).lineLimit(8)
                    Text(response.clipped ? "Nativer Antwortausschnitt · vollständigen Verlauf darunter lesen."
                        : "Antwort aus dem bestätigten nativen Turn · kann weitere Eingaben dieses Turns beantworten.")
                        .font(.caption).foregroundStyle(CockpitSignal.secondary)
                } else if let notice {
                    Text(notice).font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
                Button("Antwort prüfen") { refresh(receipt) }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle()).disabled(reading)
            } label: {
                Text("Anfrage \(receipt.receiptID.uuidString.prefix(8)) · \(status(receipt))")
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }.padding(.horizontal, 12).padding(.vertical, 6)
                .task(id: "\(receipt.receiptID)|\(receipt.phase)|\(receipt.nativeTurnID ?? "")") {
                    refresh(receipt)
                }
                .onChange(of: activity) { _, _ in refresh(receipt) }
                .onDisappear { readTask?.cancel() }
        }
    }

    private func refresh(_ receipt: NativeInstructionReceipt) {
        readTask?.cancel()
        result = nil; notice = nil
        guard receipt.nativeTurnID != nil,
              [.accepted, .resultSubmitted, .verified].contains(receipt.phase) else { return }
        reading = true
        readTask = Task {
            defer {
                if !Task.isCancelled {
                    reading = false
                }
            }
            do {
                let current = try await read(receipt)
                guard !Task.isCancelled else { return }
                result = current
                if current?.response?.coverage != .explicitFinal {
                    notice = "Native Annahme bestätigt; noch keine zugeordnete finale Antwort lesbar."
                }
            } catch {
                guard !Task.isCancelled else { return }
                notice = "Antwortquelle derzeit nicht lesbar; ursprünglichen Lead-Verlauf darunter prüfen."
            }
        }
    }

    private func status(_ receipt: NativeInstructionReceipt) -> String {
        if result?.response?.coverage == .explicitFinal {
            return "native Antwort lesbar"
        }
        return CockpitRootView.companionChatMessageStatus(receipt)
    }
}
