import AutomationDomain
import DesignSystem
import SwiftUI

struct ScheduledActionDetail: View {
    let action: ScheduledAction
    let runs: [ScheduledRun]
    let targetTitle: String
    let edit: @MainActor () -> Void
    let run: @MainActor (UUID) -> Void
    let changeStatus: @MainActor (ScheduledAction.Status) -> Void
    let skip: @MainActor () -> Void
    @State private var requestID = UUID()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(action.title).font(.cockpitSignal(.title2)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Image(systemName: action.authorityState == .sharp ? "checkmark.seal.fill"
                        : action.authorityState == .changed ? "exclamationmark.triangle.fill" : "lock.slash")
                    Text("Zustand: \(action.authorityState.title)")
                    if action.authorityState == .changed {
                        Text("Inhalt geändert; alte Zustimmung gilt nicht.").foregroundStyle(CockpitSignal.secondary)
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(action.authorityState == .sharp ? CockpitSignal.doneText
                    : action.authorityState == .changed ? CockpitSignal.workingText : CockpitSignal.secondary)
                .accessibilityIdentifier("schedule-authority-\(action.authorityState.rawValue)")
                Text(targetTitle).font(.headline)
                Text(action.instruction).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text("\(action.rule.title) · \(action.timeZoneID)").foregroundStyle(CockpitSignal.secondary)
                Text("Verpasste Termine: \(action.missedPolicy.title)").font(.caption)
                if let next = action.nextRunAt {
                    Text(next, format: .dateTime).font(.headline)
                }
                HStack(spacing: CockpitSpacing.small) {
                    Button(String(localized: "Bearbeiten", bundle: .main), action: edit)
                    Button(action.status == .archived ? "Wiederherstellen" : action
                        .status == .paused ? "Fortsetzen" : "Pausieren") {
                            changeStatus(action.status == .active ? .paused : .active)
                        }.disabled(![.active, .paused, .archived].contains(action.status))
                    Button(String(localized: "Jetzt ausführen", bundle: .main)) { run(requestID) }
                        .disabled([.completed, .archived].contains(action.status) || runs
                            .contains { !$0.status.isTerminal })
                }.buttonStyle(CockpitSignalCapsuleButtonStyle())
                HStack(spacing: CockpitSpacing.small) {
                    Button(String(localized: "Nächsten Termin überspringen", bundle: .main), action: skip)
                        .disabled(action.nextRunAt == nil)
                    Button(String(localized: "Archivieren", bundle: .main)) { changeStatus(.archived) }
                }.buttonStyle(CockpitSignalCapsuleButtonStyle())
                Rectangle().fill(CockpitSignal.stroke).frame(height: 1)
                Text("Ausführungen", bundle: .main).font(.headline)
                if runs.isEmpty {
                    Text("Noch keine Ausführung", bundle: .main).foregroundStyle(CockpitSignal.secondary)
                }
                ForEach(runs) { run in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(run.status.title).bold(); Spacer(); Text(run.scheduledAt, format: .dateTime)
                                .font(.caption)
                        }
                        if let reason = run.reason {
                            Text(reason).font(.caption).textSelection(.enabled)
                        }
                        if let receipt = run
                            .receiptID {
                            Text("Beleg: \(receipt)").font(.caption).foregroundStyle(CockpitSignal.secondary)
                        }
                        if !run.workPackageIDs
                            .isEmpty {
                            Text("\(run.workPackageIDs.count) Arbeitsauftrag/-aufträge").font(.caption)
                        }
                    }.padding(.vertical, 4)
                }
            }.padding().frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(action.id)
        .onChange(of: runs.first?.finishedAt) { _, date in
            if date != nil {
                requestID = UUID()
            }
        }
    }
}
