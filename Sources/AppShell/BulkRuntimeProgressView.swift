import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

struct BulkRuntimeProgressView: View {
    let operation: BulkRuntimeOperationController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    operation.isRunning ? "Sessions werden umgestellt" : "Sammelwechsel abgeschlossen",
                    systemImage: operation.isRunning ? "arrow.triangle.2.circlepath" : "checklist",
                )
                Spacer()
                Text(operation.summary).foregroundStyle(CockpitSignal.secondary)
            }
            if operation.isRunning {
                ProgressView(value: Double(operation.results.count), total: Double(operation.total))
                if let name = operation.currentName {
                    Text(verbatim: name).font(.callout)
                }
                if let resource {
                    Text(verbatim: resource.title + " · " + resource.detail)
                        .font(.caption).foregroundStyle(CockpitSignal.secondary)
                } else {
                    Text("Zielkonfiguration prüfen und Wechsel abschließen …")
                        .font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
                Text("Der Vorgang läuft auch bei geschlossenem Dialog im Hintergrund weiter.")
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            if !operation.results.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(operation.results) { result in
                            Label {
                                Text(verbatim: result.text)
                            } icon: {
                                Image(systemName: symbol(result.receipt.outcome))
                                    .foregroundStyle(role(result.receipt.outcome).text)
                            }
                            .font(.caption).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }.frame(maxHeight: 160)
            }
        }
        .accessibilityIdentifier("runtime.bulk.progress")
    }

    private var resource: CockpitResourceState? {
        guard case let .session(id)? = operation.current else { return nil }
        return CockpitResourceComposition.shared.state(for: id)
    }

    /// Applied is done, a failure or unconfirmed switch needs the user, the rest are plain facts.
    private func role(_ outcome: BulkRuntimeControlReceipt.Outcome) -> CockpitSignal.Role {
        switch outcome {
        case .applied: .done
        case .failed, .unconfirmed: .error
        case .unchanged, .cancelled: .muted
        }
    }

    private func symbol(_ outcome: BulkRuntimeControlReceipt.Outcome) -> String {
        switch outcome {
        case .applied: "checkmark.circle.fill"
        case .unchanged: "equal.circle"
        case .failed: "xmark.circle.fill"
        case .unconfirmed: "exclamationmark.triangle"
        case .cancelled: "stop.circle"
        }
    }
}
