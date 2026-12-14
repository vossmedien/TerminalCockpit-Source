import CockpitInboxFeature
import CodexAPI
import DesignSystem
import Foundation
import SessionFeature
import SwiftUI

struct ProjectSessionPicker: View {
    var projectName: String?
    let entries: [ProjectSessionReference]
    let state: WorkspaceSessionCatalogController.State
    let failures: [SessionCatalogFailure]
    let actions: ProjectSessionActions
    let dismiss: () -> Void
    var allowsAdvancedActions = true

    @State var search = ""
    @State var showsArchived = false
    @State var selectedID: CodexThreadKey?
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            header
            HStack {
                TextField("Sessions suchen", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                    .onSubmit(activateSelected)
                    .accessibilityLabel("Sessions suchen")
                    .accessibilityValue(
                        search.isEmpty ? String(localized: "Kein Suchfilter", bundle: .main) : search,
                    )
                    .accessibilityHint(String(
                        localized: "Filtert nach Session, Aufgabe, Account, Branch oder Herkunft",
                        bundle: .main,
                    ))
                Toggle(String(localized: "Archivierte Sessions", bundle: .main), isOn: $showsArchived)
                    .toggleStyle(.checkbox)
                    .fixedSize()
            }
            sessionList
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            selectedThreadContext
            footer
        }
        .padding(CockpitSpacing.medium)
        .frame(width: 560, height: 390)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Projektbezogener Sessionwechsel", bundle: .main))
        .accessibilityValue(pickerAccessibilityValue)
        .onAppear {
            searchFocused = true
            selectFirstResult()
        }
        .onChange(of: search) { selectFirstResult() }
        .onChange(of: showsArchived) { selectFirstResult() }
        .onExitCommand(perform: dismiss)
    }

    private var header: some View {
        HStack {
            Text(projectName.map { String(localized: "Sessions in \($0)", bundle: .main) } ?? String(
                localized: "Sessions in diesem Projekt",
                bundle: .main,
            ))
            .font(.cockpitSignal(.headline))
            .foregroundStyle(CockpitSignal.paper)
            Spacer()
            Button(String(localized: "Neue Session", bundle: .main), systemImage: "plus") {
                closeThen(actions.create)
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }
    }

    @ViewBuilder
    private var sessionList: some View {
        switch state {
        case .unavailable:
            CockpitSignalEmptyState(
                String(localized: "Sessionkatalog nicht konfiguriert", bundle: .main),
                systemImage: "person.crop.circle.badge.xmark",
                message: String(
                    localized: "Lege ein Codex-Accountprofil an oder repariere dessen Anmeldung.",
                    bundle: .main,
                ),
                actionTitle: String(localized: "Accounts & Anmeldung …", bundle: .main),
            ) {
                closeThen(actions.authenticate)
            }
            .accessibilityValue(String(localized: "Account- oder App-Server-Quelle fehlt", bundle: .main))
        case .loading:
            ProgressView(String(localized: "Sessions werden geladen …", bundle: .main))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel(String(localized: "Sessions werden geladen", bundle: .main))
        case .loaded, .partialFailure:
            if filteredEntries.isEmpty {
                emptySessionList
            } else {
                List(filteredEntries.prefix(100), selection: $selectedID) { entry in
                    ProjectSessionRow(
                        entry: entry,
                        actions: rowActions(for: entry),
                        allowsAdvancedActions: allowsAdvancedActions,
                        unarchiveState: actions.unarchiveState(entry),
                    )
                    .tag(entry.id)
                }
                .listStyle(.inset)
            }
        }
    }
}
