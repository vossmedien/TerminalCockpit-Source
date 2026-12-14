import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import PersistenceAPI
import ReleaseChannelFeature
import SwiftUI

struct CockpitSidebarRecentSection: View {
    @AppStorage("cockpit.sidebar.recent.expanded") private var isExpanded = false
    @State private var showsResetConfirmation = false
    let workspace: CockpitRecentWorkspace
    let mode: SidebarPresentationMode
    let projects: [PersistedProject]
    let sessions: [WorkspaceSession]
    var query = ""
    var openProject: ((ProjectID) -> Void)?
    var openSession: ((SessionID) -> Void)?

    var body: some View {
        let visible = workspace.entries.filter(matches)
        if !visible.isEmpty {
            HStack(spacing: 0) {
                Button { isExpanded.toggle() } label: {
                    HStack(spacing: CockpitSpacing.small) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .frame(width: 18)
                        if mode == .expanded {
                            Text(String(localized: "Zuletzt geöffnet", bundle: .main))
                            Spacer(minLength: 0)
                            Text("\(visible.count)").foregroundStyle(CockpitSignal.secondary)
                        }
                    }
                    .font(.callout)
                    .frame(maxWidth: .infinity, minHeight: CockpitLayout.minimumInteractiveSize, alignment: .leading)
                    .padding(.horizontal, CockpitSpacing.small)
                    .contentShape(.rect)
                }
                .buttonStyle(CockpitRowButtonStyle())
                .help(String(localized: "Zuletzt geöffnet", bundle: .main))
                .accessibilityLabel(String(localized: "Zuletzt geöffnet", bundle: .main))
                .accessibilityValue(isExpanded
                    ? String(localized: "ausgeklappt", bundle: .main)
                    : String(localized: "eingeklappt", bundle: .main))
                .accessibilityIdentifier("sidebar.recent.disclosure")
                if mode == .expanded {
                    Menu {
                        Button(String(localized: "Liste zurücksetzen", bundle: .main), role: .destructive) {
                            showsResetConfirmation = true
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .frame(width: 24, height: 24)
                            .contentShape(.rect)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(String(localized: "Zuletzt geöffnet zurücksetzen", bundle: .main))
                    .accessibilityLabel(String(localized: "Zuletzt geöffnet zurücksetzen", bundle: .main))
                    .accessibilityIdentifier("sidebar.recent.menu")
                }
            }
            .confirmationDialog(
                String(localized: "Zuletzt geöffnet zurücksetzen?", bundle: .main),
                isPresented: $showsResetConfirmation,
                titleVisibility: .visible,
            ) {
                Button(String(localized: "Liste zurücksetzen", bundle: .main), role: .destructive) {
                    workspace.reset()
                }
                Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) {}
            } message: {
                Text(String(
                    localized: "Nur die Verlaufsliste wird geleert. Sessions und Kacheln bleiben erhalten.",
                    bundle: .main,
                ))
            }
            if isExpanded {
                ForEach(visible) { entry in
                    recentRow(entry)
                }
            }
        }
    }

    private func recentRow(_ entry: CockpitRecentWorkspace.Entry) -> some View {
        let label = title(entry.target)
        return Button { open(entry.target) } label: {
            HStack(spacing: CockpitSpacing.small) {
                Image(systemName: symbol(entry.target)).frame(width: 18)
                if mode == .expanded {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label).font(.callout).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                        HStack(spacing: 4) {
                            if entry.isInitialFallback {
                                Text(String(localized: "Initialstand · aktualisiert", bundle: .main))
                            }
                            Text(entry.lastOpenedAt, format: .dateTime.day().month().hour().minute())
                        }
                        .font(.caption2).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, minHeight: CockpitLayout.minimumInteractiveSize, alignment: .leading)
            .padding(.horizontal, CockpitSpacing.small)
            .contentShape(.rect)
        }
        .buttonStyle(CockpitRowButtonStyle())
        .disabled(!canOpen(entry.target))
        .help(help(entry, title: label))
        .accessibilityLabel(help(entry, title: label))
        .accessibilityIdentifier("sidebar.recent.\(entry.target.storageID)")
    }

    private func title(_ target: CockpitRecentWorkspace.Target) -> String {
        switch target {
        case let .project(id):
            projects.first { $0.id == id }?.name ?? String(localized: "Projekt nicht geladen", bundle: .main)
        case let .session(id):
            sessions.first { $0.id == id }.map { SessionDisplayName.label(for: $0, among: sessions) }
                ?? String(localized: "Session nicht geladen", bundle: .main)
        }
    }

    private func symbol(_ target: CockpitRecentWorkspace.Target) -> String {
        switch target {
        case .project: "folder"
        case .session: "terminal"
        }
    }

    private func matches(_ entry: CockpitRecentWorkspace.Entry) -> Bool {
        let path: String = switch entry.target {
        case let .project(id): projects.first { $0.id == id }?.canonicalPath ?? ""
        case let .session(id): sessions.first { $0.id == id }?.path ?? ""
        }
        let haystack = "\(title(entry.target)) \(path) \(entry.target.storageID)"
        return query.split(whereSeparator: \.isWhitespace).allSatisfy {
            haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    private func canOpen(_ target: CockpitRecentWorkspace.Target) -> Bool {
        switch target {
        case let .project(id): openProject != nil && projects.contains { $0.id == id }
        case let .session(id): openSession != nil && sessions.contains { $0.id == id }
        }
    }

    private func open(_ target: CockpitRecentWorkspace.Target) {
        guard canOpen(target) else { return }
        switch target {
        case let .project(id): openProject?(id)
        case let .session(id): openSession?(id)
        }
    }

    private func help(_ entry: CockpitRecentWorkspace.Entry, title: String) -> String {
        let provenance = entry.isInitialFallback
            ? String(localized: "Initialstand aus letzter Aktualisierung", bundle: .main)
            : String(localized: "Zuletzt manuell geöffnet", bundle: .main)
        return "\(title) · \(provenance): \(entry.lastOpenedAt.formatted()) · \(entry.target.storageID)"
    }
}

extension CockpitSidebar {
    @ViewBuilder
    func recentSection(query: String) -> some View {
        if let recentWorkspace {
            CockpitSidebarRecentSection(
                workspace: recentWorkspace, mode: mode, projects: projects, sessions: recentSessions ?? sessions,
                query: query,
                openProject: openRecentProject, openSession: openRecentSession,
            )
        }
    }
}
