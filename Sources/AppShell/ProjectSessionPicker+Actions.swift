import SessionFeature
import SwiftUI

extension ProjectSessionPicker {
    func activateSelected() {
        guard let entry = selectedEntry, !actions.unarchiveState(entry).isRunning else { return }
        if entry.archived {
            actions.unarchive(entry)
        } else {
            closeThen { actions.openHere(entry) }
        }
    }

    func activateSelectedAndOpen() {
        guard let entry = selectedEntry,
              entry.archived,
              !actions.unarchiveState(entry).isRunning
        else { return }
        actions.unarchiveAndOpen(ProjectSessionUnarchiveAndOpenRequest(
            reference: entry,
            dismissAfterConfirmation: dismiss,
        ))
    }

    func selectFirstResult() {
        guard selectedID == nil || !filteredEntries.contains(where: { $0.id == selectedID }) else { return }
        selectedID = filteredEntries.first?.id
    }

    func rowActions(for entry: ProjectSessionReference) -> SessionEntryActions {
        SessionEntryActions(
            open: { closeThen { actions.openHere(entry) } },
            openInNewTile: { closeThen { actions.openInNewTile(entry) } },
            fork: { closeThen { actions.fork(entry) } },
            handoff: { closeThen { actions.handoff(entry) } },
            rename: { closeThen { actions.rename(entry) } },
            archive: { closeThen { actions.archive(entry) } },
            unarchive: {
                guard !actions.unarchiveState(entry).isRunning else { return }
                actions.unarchive(entry)
            },
            unarchiveAndOpen: {
                guard !actions.unarchiveState(entry).isRunning else { return }
                actions.unarchiveAndOpen(ProjectSessionUnarchiveAndOpenRequest(
                    reference: entry,
                    dismissAfterConfirmation: dismiss,
                ))
            },
        )
    }

    func selectedActionMenu(_ entry: ProjectSessionReference) -> some View {
        SelectedSessionActionMenu(
            actions: rowActions(for: entry),
            archived: entry.archived,
            unarchiveState: actions.unarchiveState(entry),
        )
    }

    func closeThen(_ action: @escaping () -> Void) {
        dismiss()
        Task { @MainActor in
            await Task.yield()
            action()
        }
    }
}
