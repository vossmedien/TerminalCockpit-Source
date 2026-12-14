import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import SessionFeature
import SwiftUI

struct SessionCommandDialogsModifier: ViewModifier {
    @Binding var pendingOpen: PendingSessionOpen?
    @Binding var pendingRename: PendingSessionRename?
    @Binding var pendingArchive: PendingSessionArchive?
    @Binding var pendingHandoff: PendingSessionHandoff?

    let openInNewTile: (PendingSessionOpen) -> Void
    let interruptCurrentAndOpen: (PendingSessionOpen) -> Void
    let interruptSelectedAndOpen: (PendingSessionOpen) -> Void
    let rename: (PendingSessionRename, String) -> Void
    let archive: (PendingSessionArchive) -> Void
    let manageAccounts: () -> Void
    let loadModels: (AccountID) async -> [RuntimeModelChoice]
    let loadHandoffPreview: (PendingSessionHandoff, SessionRuntimeTarget, RuntimeSwitchOptions) async throws
        -> RuntimeSwitchPreview
    let handoff: (PendingSessionHandoff, SessionRuntimeTarget, RuntimeSwitchOptions) -> Void

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                openTitle,
                isPresented: openBinding,
                titleVisibility: .visible,
                actions: openActions,
                message: { Text(openMessage) },
            )
            .cockpitSheet(item: $pendingRename) { request in
                SessionRenameSheet(request: request) { name in rename(request, name) }
            }
            .cockpitSheet(item: $pendingHandoff) { request in
                RuntimeSwitchSheet(
                    request: request, loadModels: loadModels, manageAccounts: manageAccounts,
                    loadPreview: loadHandoffPreview,
                ) {
                    handoff(request, $0, $1)
                }
            }
            .confirmationDialog(
                String(localized: "Session archivieren?", bundle: .main),
                isPresented: archiveBinding,
                titleVisibility: .visible,
            ) {
                if let request = pendingArchive {
                    Button(archiveTitle(request), role: .destructive) { archive(request) }
                }
                Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { pendingArchive = nil }
            } message: {
                Text(String(localized: "Die Session bleibt wiederherstellbar und wird nicht gelöscht.", bundle: .main))
            }
    }
}

private extension SessionCommandDialogsModifier {
    var openBinding: Binding<Bool> {
        Binding(get: { pendingOpen != nil }, set: {
            if !$0 {
                pendingOpen = nil
            }
        })
    }

    var archiveBinding: Binding<Bool> {
        Binding(get: { pendingArchive != nil }, set: {
            if !$0 {
                pendingArchive = nil
            }
        })
    }

    var openTitle: String {
        switch pendingOpen?.conflict {
        case .currentProcessRunning: String(localized: "In dieser Kachel läuft noch eine Session", bundle: .main)
        case .selectedThreadActive: String(localized: "Die ausgewählte Session arbeitet noch", bundle: .main)
        case .bothProcessesRunning: String(localized: "Beide Sessions arbeiten noch", bundle: .main)
        case nil: String(localized: "Session öffnen?", bundle: .main)
        }
    }

    var openMessage: String {
        switch pendingOpen?.conflict {
        case .currentProcessRunning:
            String(
                localized:
                "Du kannst sie weiterlaufen lassen und eine neue Kachel verwenden oder sie ausdrücklich unterbrechen.",
                bundle: .main,
            )
        case .selectedThreadActive:
            String(
                localized: """
                Eine zweite TUI würde Doppelsteuerung riskieren. \
                Unterbrich den aktiven Turn oder lass ihn weiterlaufen.
                """,
                bundle: .main,
            )
        case .bothProcessesRunning:
            String(
                localized: """
                Keine Session wird still beendet. \
                Öffne sicher in einer neuen Kachel oder unterbrich beide ausdrücklich.
                """,
                bundle: .main,
            )
        case nil: ""
        }
    }

    @ViewBuilder
    func openActions() -> some View {
        if let request = pendingOpen {
            switch request.conflict {
            case .currentProcessRunning:
                Button(String(localized: "Weiterlaufen lassen · neue Kachel", bundle: .main)) { openInNewTile(request) }
                Button(String(localized: "Unterbrechen · hier öffnen", bundle: .main), role: .destructive) {
                    interruptCurrentAndOpen(request)
                }
            case .selectedThreadActive:
                Button(String(localized: "Aktiven Turn unterbrechen und öffnen", bundle: .main), role: .destructive) {
                    interruptSelectedAndOpen(request)
                }
                Button("Weiterlaufen lassen", role: .cancel) { pendingOpen = nil }
            case .bothProcessesRunning:
                Button(String(localized: "Ausgewählte unterbrechen · neue Kachel", bundle: .main)) {
                    interruptSelectedAndOpen(request)
                }
                Button(String(localized: "Beide unterbrechen · hier öffnen", bundle: .main), role: .destructive) {
                    interruptCurrentAndOpen(request)
                }
                Button("Beide weiterlaufen lassen", role: .cancel) { pendingOpen = nil }
            }
            Button("Wechsel abbrechen", role: .cancel) { pendingOpen = nil }
        }
    }

    func archiveTitle(_ request: PendingSessionArchive) -> String {
        request.stopsRunningTile
            ? String(localized: "Stoppen und archivieren", bundle: .main)
            : String(localized: "Archivieren", bundle: .main)
    }
}

private struct SessionRenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let save: (String) -> Void
    @State private var name: String

    init(request: PendingSessionRename, save: @escaping (String) -> Void) {
        self.save = save
        _name = State(initialValue: request.reference.title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(String(localized: "Session umbenennen", bundle: .main)).font(.headline)
            TextField("Sessionname", text: $name).textFieldStyle(.roundedBorder).onSubmit(submit)
            HStack {
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main)) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Sichern", bundle: .main), action: submit).keyboardShortcut(.defaultAction)
                    .buttonStyle(CockpitSignalActionButtonStyle())
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func submit() {
        save(name)
        dismiss()
    }
}
