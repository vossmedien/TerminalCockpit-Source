import CoreDomain
import DesignSystem
import Foundation
import PersistenceAPI
import SwiftUI

struct ProjectSidebarRow: View {
    let project: PersistedProject
    let mode: SidebarPresentationMode
    let isSelected: Bool
    let isReachable: Bool
    let runtimeStatus: ProjectRuntimeStatus
    var runtimeSessions: [WorkspaceSession] = []
    /// Resolved by the sidebar: the row compares values and reads no store of every tile.
    var runningSessionIDs: Set<SessionID> = []
    var sessionStatuses: [SessionID: SessionStatus]?
    let select: () -> Void
    let actions: ProjectSidebarActions
    /// The first five things the project's sessions run in the background right now, "Kind: label".
    var backgroundLabels: [String] = []
    var isProjectStopped = false
    /// Who stopped the project's sessions; nil shows the plain ended process.
    var stoppedTitle: String?
    /// Only compared: the action menu reads the choice itself, so a change must run this row again.
    var isCustomerProject = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CockpitStallDiagnostics.sidebarRowBodies.counted(row)
            if mode == .expanded {
                // Outside the row's button, so a click opens the activity or resumes instead of selecting.
                Group {
                    if isProjectStopped {
                        ScopeStopLockBadge(scope: .project(project.id), compact: true)
                    } else {
                        WorkerActivityChip(
                            scope: .project(project.id),
                            title: String(localized: "Aktivität · \(project.name)", bundle: .main),
                            font: .caption2.weight(.medium),
                        )
                    }
                }
                .padding(.leading, 22 + CockpitSpacing.medium + CockpitSpacing.small).padding(.bottom, 4)
            }
        }
        .cockpitRowHoverSurface()
        .cockpitSignalSelection(isSelected)
    }

    private var row: some View {
        let runtimeIndicators = runtimeIndicators
        return HStack(spacing: 0) {
            Button(action: select) {
                HStack(spacing: CockpitSpacing.medium) {
                    projectMark
                        .overlay(alignment: .topTrailing) {
                            if mode != .expanded {
                                if let status = runtimeStatus.status, status != .stopped {
                                    SessionStatusMark(status: status, size: 9).sessionFinishGlow(status)
                                        .offset(x: 6, y: -5)
                                }
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if mode != .expanded, runtimeIndicators.fastCount > 0 {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(CockpitSignal.workingText)
                                    .offset(x: 6, y: 5)
                                    .accessibilityHidden(true)
                            }
                        }
                    if mode == .expanded {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(project.name)
                                .fontWeight(isSelected ? .semibold : .regular)
                                .foregroundStyle(CockpitSignal.paper)
                                .lineLimit(1)
                            HStack(spacing: 5) {
                                if let status = runtimeStatus.status {
                                    SessionStatusMark(status: status, size: 9).sessionFinishGlow(status)
                                }
                                // The counts beside it say how many; the word stays short for the narrow row.
                                Text(statusTitle).help(statusTitle).font(.caption2.weight(.medium))
                                    .foregroundStyle(statusColor).lineLimit(1)
                            }
                            ProjectSidebarRuntimeIndicators(summary: runtimeIndicators)
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        if !isReachable {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(CockpitSignal.workingText)
                                .accessibilityLabel(String(localized: "Projektordner nicht erreichbar", bundle: .main))
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .padding(.horizontal, CockpitSpacing.small)
                .contentShape(.rect)
            }
            .buttonStyle(CockpitRowButtonStyle(showsHover: false))
            .help(helpText(runtimeIndicators))
            .accessibilityLabel(accessibilityLabel)
            if mode == .expanded {
                ProjectSidebarActionMenu(
                    project: project,
                    isReachable: isReachable,
                    actions: actions,
                )
                .padding(.trailing, CockpitSpacing.xSmall)
            }
        }
        .frame(maxWidth: .infinity, minHeight: CockpitLayout.minimumInteractiveSize)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            ProjectSidebarActionItems(
                project: project,
                isReachable: isReachable,
                actions: actions,
            )
        }
    }

    /// The project's colour tile as on the iPhone; a missing folder keeps the folder symbol in amber.
    @ViewBuilder
    private var projectMark: some View {
        if isReachable {
            CockpitMonogram(project: project.name, size: 20).frame(width: 22)
        } else {
            Image(systemName: "folder.badge.questionmark")
                .frame(width: 22)
                .foregroundStyle(CockpitSignal.workingText)
        }
    }

    private var statusColor: Color {
        runtimeStatus.status.map { $0 == .ready ? CockpitSignal.secondary : $0.color } ?? CockpitSignal.secondary
    }

    private var statusTitle: String {
        guard runtimeStatus.status == .stopped else {
            return backgroundLabels.isEmpty ? runtimeStatus.title : runtimeStatus.shortTitle
        }
        return stoppedTitle ?? runtimeStatus.endedTitle
    }

    private var runtimeIndicators: ProjectSidebarRuntimeSummary {
        .init(
            sessions: runtimeSessions,
            info: SessionRuntimeMonitor.shared.infos(for: runtimeSessions.map(\.id)),
            isRunning: { runningSessionIDs.contains($0.id) },
            status: sessionStatuses.map { statuses in { statuses[$0.id] ?? .ready } },
        )
    }

    private func helpText(_ runtimeIndicators: ProjectSidebarRuntimeSummary) -> String {
        let status = runtimeStatus.accessibilityLabel
        let work = backgroundLabels.isEmpty ? "" : "\n" + backgroundLabels.joined(separator: "\n")
        let existing = isReachable ? "\(project.name) · \(status)\(work)\n\(project.canonicalPath)" : String(
            localized: "\(project.name): Ordner fehlt – über das Kontextmenü reparieren",
            bundle: .main,
        )
        return [existing, runtimeIndicators.helpText].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private var accessibilityLabel: String {
        isReachable
            ? AccessibilityPresentation.projectRow(
                name: project.name, status: runtimeStatus.title, sessionCount: runtimeSessions.count,
            )
            : String(localized: "\(project.name), Projektordner nicht erreichbar", bundle: .main)
    }
}

/// Under load the root rebuilds the sidebar several times a second with new closures, and every row
/// ran its body with it (TC#39, build 1881: 27–32 row bodies per root body). Only the row's own data
/// decides now; `select` and `actions` forward into the root's shared state, so an older one stays valid.
extension ProjectSidebarRow: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.project == rhs.project && lhs.mode == rhs.mode && lhs.isSelected == rhs.isSelected
                && lhs.isReachable == rhs.isReachable && lhs.runtimeStatus == rhs.runtimeStatus
                && lhs.runtimeSessions == rhs.runtimeSessions && lhs.runningSessionIDs == rhs.runningSessionIDs
                && lhs.sessionStatuses == rhs.sessionStatuses && lhs.backgroundLabels == rhs.backgroundLabels
                && lhs.isProjectStopped == rhs.isProjectStopped && lhs.stoppedTitle == rhs.stoppedTitle
                && lhs.isCustomerProject == rhs.isCustomerProject
        }
    }
}

struct ProjectRuntimeStatus: Equatable {
    let sessionCount: Int
    /// The shared status of every session of the project.
    var statuses: [SessionStatus] = []
    var hasProjectLead = false
    /// The leads' own statuses: they never count as running workers, but a running lead outranks
    /// stopped side tiles, so the row shows what the project actually does.
    var leadStatuses: [SessionStatus] = []
    /// The earliest named reset of a limited session; a limit is a state of its own, not "wartet".
    var limitResetsAt: Date?

    /// The most urgent status stands for the project; nil without sessions.
    var status: SessionStatus? {
        (statuses + leadStatuses).min { $0.urgency < $1.urgency }
    }

    private var workerStatus: SessionStatus? {
        statuses.min { $0.urgency < $1.urgency }
    }

    private var leadStatus: SessionStatus? {
        leadStatuses.min { $0.urgency < $1.urgency }
    }

    /// The lead stands for the project: its status is named as the lead's.
    private var showsLead: Bool {
        guard let leadStatus else { return false }
        return workerStatus.map { leadStatus.urgency < $0.urgency } ?? true
    }

    var busyCount: Int {
        statuses.count(where: \.isBusy)
    }

    var title: String {
        if let combinedTitle {
            return combinedTitle
        }
        guard let status else {
            return hasProjectLead
                ? String(localized: "Projekt-Lead", bundle: .main)
                : String(localized: "Keine Session", bundle: .main)
        }
        if showsLead {
            return String(localized: "Projekt-Lead · \(limitTitle(status) ?? status.shortTitle)", bundle: .main)
        }
        if let limit = limitTitle(status) {
            return limit
        }
        guard busyCount > 1, status.isBusy else { return status.title }
        return String(localized: "\(status.title) · \(busyCount) laufen", bundle: .main)
    }

    /// The title without the status's own count, for a row that shows the counts beside it.
    var shortTitle: String {
        if let combinedTitle {
            return combinedTitle
        }
        guard let status, !showsLead else { return title }
        if let limit = limitTitle(status) {
            return limit
        }
        guard busyCount > 1, status.isBusy else { return status.shortTitle }
        return String(localized: "\(status.shortTitle) · \(busyCount) laufen", bundle: .main)
    }

    /// "Limit bis Sa., 31.10., 14:00" when the project stands on a limit Claude named the reset of.
    private func limitTitle(_ status: SessionStatus) -> String? {
        guard status == .limited, let limitResetsAt else { return nil }
        let reset = limitResetsAt.formatted(.dateTime.weekday(.abbreviated).day().month(.twoDigits).hour().minute())
        return String(localized: "Limit bis \(reset)", bundle: .main)
    }

    /// A question in one session must not hide the work or limit in another session.
    private var combinedTitle: String? {
        if !showsLead, let mix = SidebarProjectActivity.restingMixTitle(statuses) {
            return mix
        }
        var parts: [String] = []
        if busyCount > 0 {
            parts.append(busyCount == 1
                ? String(localized: "1 läuft", bundle: .main)
                : String(localized: "\(busyCount) laufen", bundle: .main))
        }
        let questions = statuses.count { $0 == .waiting }
        if questions > 0 {
            parts.append(questions == 1
                ? String(localized: "1 Frage", bundle: .main)
                : String(localized: "\(questions) Fragen", bundle: .main))
        }
        let limits = statuses.count { $0 == .limited }
        if limits > 0 {
            parts.append(String(localized: "\(limits) Limit", bundle: .main))
        }
        let blocked = statuses.count { $0 == .blocked }
        if blocked > 0 {
            parts.append(String(localized: "\(blocked) blockiert", bundle: .main))
        }
        let failures = statuses.count { $0 == .failed }
        if failures > 0 {
            parts.append(String(localized: "\(failures) Fehler", bundle: .main))
        }
        return parts.count > 1 ? parts.joined(separator: " · ") : nil
    }

    var accessibilityLabel: String {
        sessionCount <= 1 ? title : "\(title), \(sessionCount) Sessions"
    }
}
