import Foundation
import SessionFeature
import SwiftUI

struct SessionEntryActions {
    let open: () -> Void
    let openInNewTile: () -> Void
    let fork: () -> Void
    let handoff: () -> Void
    let rename: () -> Void
    let archive: () -> Void
    let unarchive: () -> Void
    let unarchiveAndOpen: () -> Void
}

struct SessionEntryActionMenu: View {
    let actions: SessionEntryActions
    let title: String
    let archived: Bool
    let unarchiveState: ProjectSessionUnarchiveState

    var body: some View {
        Menu(title, systemImage: "ellipsis.circle") {
            if archived {
                Button(unarchiveState.restoreActionTitle, systemImage: "arrow.clockwise", action: actions.unarchive)
                Button(
                    unarchiveState.restoreAndOpenActionTitle,
                    systemImage: "arrow.uturn.backward.circle.fill",
                    action: actions.unarchiveAndOpen,
                )
            } else {
                Button(
                    String(localized: "In neuer Kachel öffnen", bundle: .main),
                    systemImage: "plus.rectangle.on.rectangle",
                    action: actions.openInNewTile,
                )
                Button("Fork erstellen", systemImage: "arrow.triangle.branch", action: actions.fork)
                Button(
                    String(localized: "An anderen Account übergeben …", bundle: .main),
                    systemImage: "person.2.badge.gearshape",
                    action: actions.handoff,
                )
                Button("Umbenennen", systemImage: "pencil", action: actions.rename)
                Divider()
                Button("Archivieren", systemImage: "archivebox", role: .destructive, action: actions.archive)
            }
        }
        .fixedSize()
    }
}

struct SelectedSessionActionMenu: View {
    let actions: SessionEntryActions
    let archived: Bool
    let unarchiveState: ProjectSessionUnarchiveState

    var body: some View {
        Menu("Aktionen", systemImage: "ellipsis.circle") {
            if archived {
                Button(unarchiveState.restoreActionTitle, systemImage: "arrow.clockwise", action: actions.unarchive)
                Button(
                    unarchiveState.restoreAndOpenActionTitle,
                    systemImage: "arrow.uturn.backward.circle.fill",
                    action: actions.unarchiveAndOpen,
                )
            } else {
                Button(
                    String(localized: "In neuer Kachel öffnen", bundle: .main),
                    systemImage: "plus.rectangle.on.rectangle",
                    action: actions.openInNewTile,
                )
                .keyboardShortcut(.return, modifiers: [.command])
                Button("Fork erstellen", systemImage: "arrow.triangle.branch", action: actions.fork)
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                Button(
                    String(localized: "An anderen Account übergeben …", bundle: .main),
                    systemImage: "person.2.badge.gearshape",
                    action: actions.handoff,
                )
                Button("Umbenennen", systemImage: "pencil", action: actions.rename)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Divider()
                Button("Archivieren", systemImage: "archivebox", role: .destructive, action: actions.archive)
                    .keyboardShortcut(.delete, modifiers: [.command])
            }
        }
        .keyboardShortcut("a", modifiers: [.command, .shift])
        .fixedSize()
    }
}
