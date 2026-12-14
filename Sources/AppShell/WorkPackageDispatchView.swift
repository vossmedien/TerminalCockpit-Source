import CockpitInboxFeature
import CoreDomain
import ReleaseChannelFeature
import SwiftUI

struct WorkPackageDispatchStatus {
    let phase: NativeInstructionReceipt.Phase
    let detail: String
}

struct WorkPackageDispatchView: View {
    let package: OrchestrationWorkPackage
    let persistedStatus: WorkPackageDispatchStatus?
    let dispatch: (OrchestrationWorkPackageID, Int) async -> String
    @State private var isDispatching = false
    @State private var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Button(String(localized: "Arbeitspaket ausführen", bundle: .main)) {
                    guard !isDispatching else { return }
                    isDispatching = true
                    Task {
                        detail = await dispatch(package.id, package.revision)
                        isDispatching = false
                    }
                }
                .disabled(isDispatching || package.status != .planned || package.activeExecutionThreadID != nil)
                .accessibilityIdentifier("workPackage.dispatch")
                if isDispatching {
                    ProgressView().controlSize(.small)
                }
            }
            Text(String(localized: "Ein Versand pro Paket; Wiederholen zeigt denselben Beleg.", bundle: .main))
                .font(.caption).foregroundStyle(.secondary)
            if let persistedStatus, persistedStatus.phase != .waiting || detail == nil {
                Text(persistedStatus.detail).font(.caption).textSelection(.enabled)
            } else if let detail {
                Text(detail).font(.caption).textSelection(.enabled)
            }
        }
    }
}
