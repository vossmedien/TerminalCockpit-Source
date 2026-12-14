import CockpitInboxFeature
import CoreDomain
import OrchestrationFeature
import SwiftUI

struct OrchestrationWorkPackagesView: View {
    let task: OrchestrationTask
    let packages: [OrchestrationWorkPackage]
    let canEdit: Bool
    let sessions: [WorkspaceSession]
    let openSession: (SessionID) -> Void
    let edit: (OrchestrationWorkPackage?) -> Void
    let dispatch: (OrchestrationWorkPackageID, Int) async -> String
    let dispatchStatus: (OrchestrationWorkPackageID) -> WorkPackageDispatchStatus?
    var referenceActions: WorkEvidenceReferenceActions = .live

    static func evidenceList(
        _ package: OrchestrationWorkPackage, actions: WorkEvidenceReferenceActions,
    ) -> WorkEvidenceReferenceList {
        WorkEvidenceReferenceList(references: package.evidence.map(\.reference), actions: actions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(String(localized: "Arbeitspakete", bundle: .main), systemImage: "square.stack.3d.up")
                    .font(.subheadline.weight(.semibold))
                Text(verbatim: "\(packages.count)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if canEdit {
                    Button(String(localized: "Arbeitspaket anlegen", bundle: .main)) { edit(nil) }
                }
            }
            acceptanceSummary
            if packages.isEmpty {
                Text(String(localized: "Noch keine Arbeitspakete zugeordnet", bundle: .main))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(packages) { package in
                packageRow(package)
            }
        }
    }

    /// Overall acceptance of the parent task; derived from the packages shown below.
    @ViewBuilder
    private var acceptanceSummary: some View {
        switch OrchestrationWorkPackageAcceptance(parentTaskID: task.id, packages: packages) {
        case .none:
            EmptyView()
        case let .pending(verified, total):
            Label(
                String(localized: "Gesamtabnahme offen: \(verified) von \(total) geprüft", bundle: .main),
                systemImage: "hourglass",
            )
            .font(.caption).foregroundStyle(.secondary)
        case let .accepted(total):
            Label(
                String(localized: "Gesamt abgenommen: alle \(total) Pakete geprüft", bundle: .main),
                systemImage: "checkmark.seal",
            )
            .font(.caption).foregroundStyle(.green)
        case let .blocked(verified, total, blockers):
            VStack(alignment: .leading, spacing: 2) {
                Label(
                    String(localized: "Gesamtabnahme blockiert: \(verified) von \(total) geprüft", bundle: .main),
                    systemImage: "exclamationmark.octagon",
                )
                .font(.caption.weight(.semibold)).foregroundStyle(.red)
                ForEach(blockers, id: \.packageID) { blocker in
                    Text(verbatim: "\(blocker.title) · \(blocker.status.title)"
                        + (blocker.reason.map { " · \($0)" } ?? ""))
                        .font(.caption).textSelection(.enabled)
                }
            }
        }
    }

    private func packageRow(_ package: OrchestrationWorkPackage) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 7) {
                Text(String(localized: "Paket-ID: \(package.id.rawValue.uuidString)", bundle: .main))
                    .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                if let reason = package.statusReason {
                    Label(reason, systemImage: "info.circle").textSelection(.enabled)
                }
                detail(String(localized: "Erwartete Rückgabe", bundle: .main), value: package.expectedReturn)
                lines(String(localized: "Quellen", bundle: .main), values: package.sourceReferences)
                lines(String(localized: "Schreib- und Zugriffsgrenzen", bundle: .main), values: package.writeBoundaries)
                lines(String(localized: "Abnahmekriterien", bundle: .main), values: package.acceptanceCriteria)
                dependencyDetail(package)
                evidenceDetail(package)
                if let result = package.resultPackage {
                    WorkResultPackageView(result: result, referenceActions: referenceActions)
                }
                executionDetail(package)
                if canEdit {
                    WorkPackageDispatchView(
                        package: package,
                        persistedStatus: dispatchStatus(package.id),
                        dispatch: dispatch,
                    )
                }
                if canEdit {
                    Button(String(localized: "Arbeitspaket bearbeiten", bundle: .main)) { edit(package) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack {
                Text(package.title).lineLimit(2)
                Spacer()
                Text(package.status.title).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func evidenceDetail(_ package: OrchestrationWorkPackage) -> some View {
        if !package.evidence.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Ergebnisbelege", bundle: .main)).font(.caption.weight(.semibold))
                Self.evidenceList(package, actions: referenceActions)
            }
        }
    }

    @ViewBuilder
    private func dependencyDetail(_ package: OrchestrationWorkPackage) -> some View {
        if !package.dependencies.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Abhängigkeiten", bundle: .main))
                    .font(.caption.weight(.semibold))
                ForEach(package.dependencies, id: \.self) { id in
                    if let dependency = packages.first(where: { $0.id == id }) {
                        Text(verbatim: "\(dependency.title) · \(dependency.status.title)")
                            .font(.caption)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func executionDetail(_ package: OrchestrationWorkPackage) -> some View {
        if let threadID = package.activeExecutionThreadID,
           let execution = package.executions.first(where: { $0.threadID == threadID }) {
            let freshness = execution.isFresh
                ? String(localized: "Aktuell", bundle: .main)
                : String(localized: "Neuabgleich nötig", bundle: .main)
            detail(String(localized: "Nativer Subagent", bundle: .main), value: threadID)
            Text(verbatim: "\(execution.nativeStatus ?? "unknown") · \(execution.model ?? "–")"
                + " · \(execution.reasoningEffort ?? "–") · \(freshness)")
                .font(.caption).foregroundStyle(.secondary)
            if let session = sessions.first(where: {
                $0.accountID == package.owner.accountID && $0.threadID == threadID
            }) {
                Button(String(localized: "Kind-Sitzung öffnen", bundle: .main)) { openSession(session.id) }
            } else {
                Text(String(localized: "Kind-Thread nicht als Cockpit-Kachel verfügbar", bundle: .main))
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Text(String(localized: "Noch kein nativer Subagent verknüpft", bundle: .main))
                .font(.caption).foregroundStyle(.secondary)
        }
        if package.executions.count > 1 {
            Text(String(localized: "Frühere Ausführungen: \(package.executions.count - 1)", bundle: .main))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func detail(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold))
            Text(value).font(.caption).textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func lines(_ title: String, values: [String]) -> some View {
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption.weight(.semibold))
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                    Text(value).font(.caption).textSelection(.enabled)
                }
            }
        }
    }
}
