import CompanionAPI
import SwiftUI

struct CompanionBindingDetails: View {
    let binding: CompanionSessionBinding

    var body: some View {
        DisclosureGroup("Ziel und Aktualität") {
            VStack(alignment: .leading, spacing: 5) {
                LabeledContent("Projekt", value: binding.projectPath)
                LabeledContent("Session", value: binding.sessionID.uuidString)
                LabeledContent("Account", value: binding.accountID.uuidString)
                LabeledContent("Verlaufaccount", value: binding.historyAccountID.uuidString)
                LabeledContent("Thread", value: binding.threadID)
                LabeledContent("Frontend", value: binding.frontendGeneration)
                LabeledContent("Backend", value: binding.backendGeneration)
                LabeledContent("Revision", value: binding.revision)
                Text("Beobachtet: \(binding.observedAt.formatted())")
                Text("Gültig bis: \(binding.validUntil.formatted())")
            }.font(.caption).textSelection(.enabled)
        }
    }
}

struct CompanionReceiptDetails: View {
    let receipt: CompanionCommandReceipt

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            LabeledContent("Status", value: receipt.phase)
            fact("Angenommen", at: receipt.acceptedAt)
            fact("Nativ zugestellt", at: receipt.deliveredAt, observedAt: receipt.nativeDeliveryObservedAt)
            fact("Wirkung bestätigt", at: receipt.appliedAt, observedAt: receipt.effectObservedAt)
            fact("Ergebnis", at: receipt.resultAt, observedAt: receipt.resultObservedAt)
            if let wait = receipt.waitReason {
                Text(wait).foregroundStyle(Theme.paper)
            }
            if let next = receipt.nextAction {
                LabeledContent("Nächste Handlung", value: next)
            }
            DisclosureGroup("Originalbeleg") {
                LabeledContent("Request", value: receipt.commandID.uuidString)
                LabeledContent("Intent", value: receipt.intentID)
                LabeledContent("Native Quittung", value: receipt.nativeReceiptID ?? "Unbekannt")
                LabeledContent("Native Anfrage", value: receipt.nativeRequestID ?? "Unbekannt")
                LabeledContent("Turn", value: receipt.nativeTurnID ?? "Unbekannt")
                LabeledContent("Quelle", value: receipt.source ?? "Unbekannt")
                Text(receipt.updatedAt, style: .date)
                CompanionBindingDetails(binding: receipt.binding)
            }
        }.font(.caption).textSelection(.enabled)
    }

    private func fact(_ label: String, at date: Date?, observedAt: Date? = nil) -> some View {
        let value = date?.formatted(date: .abbreviated, time: .standard)
            ?? observedAt.map { "Belegt · beobachtet \($0.formatted(date: .abbreviated, time: .standard))" }
            ?? "Nicht bestätigt"
        return LabeledContent(label, value: value)
    }
}
