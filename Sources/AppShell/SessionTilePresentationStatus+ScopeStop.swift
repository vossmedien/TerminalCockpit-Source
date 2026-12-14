import DesignSystem
import Foundation

extension SessionTilePresentationStatus {
    /// A stopped session or project: calmly stopped, not failed, whatever its process exit code was.
    static var scopeStopped: Self {
        Self(
            title: String(localized: "Bereich gestoppt", bundle: .main),
            systemImage: "lock.fill",
            color: CockpitSignal.secondary,
            action: nil,
            detail: String(
                localized: "Gestoppt und gesperrt, bis du „Fortsetzen“ wählst. Nichts startet automatisch.",
                bundle: .main,
            ),
        )
    }

    /// The tile's worktree was removed, typically after its integration: finished, not failed.
    /// Closing keeps its history and goal; the menu still offers to repair the folder.
    static var workingDirectoryRemoved: Self {
        Self(
            title: String(localized: "Arbeitsordner entfernt – Kachel schließen", bundle: .main),
            systemImage: "folder.badge.minus",
            color: CockpitSignal.secondary,
            action: .closeTile,
            detail: String(
                localized: """
                Der Arbeitsordner dieser Kachel existiert nicht mehr, etwa nach der Integration ihres \
                Worktrees. Verlauf und Goal bleiben beim Schließen erhalten.
                """,
                bundle: .main,
            ),
        )
    }

    /// The tile's worktree is gone and Git does not prove its work in the default branch: nothing is
    /// deleted, the branch and commit stay recoverable.
    static func worktreeMissing(_ missing: MissingWorktree) -> Self {
        let branch = missing.branch ?? String(localized: "unbekannt", bundle: .main)
        let commit = missing.commit.map { String($0.prefix(8)) }
            ?? String(localized: "kein Commit belegt", bundle: .main)
        return Self(
            title: String(localized: "Worktree fehlt, Arbeit nicht integriert", bundle: .main),
            systemImage: "folder.badge.questionmark",
            color: CockpitSignal.workingText,
            action: .repairRestore,
            detail: String(
                localized: """
                Der Arbeitsordner dieser Worker-Kachel existiert nicht mehr. Branch \(branch), letzter \
                belegter Commit \(commit): \(missing.reason). Nichts wurde gelöscht. Stelle den Worktree \
                wieder her oder integriere den Branch; danach schließt die Kachel von selbst.
                """,
                bundle: .main,
            ),
        )
    }

    /// The branch never owned a commit: the worker stopped before its first one. No integration and no
    /// success can be claimed, so the tile says what Git proved and keeps the branch recoverable.
    static func worktreeWithoutOwnWork(_ missing: MissingWorktree) -> Self {
        let branch = missing.branch ?? String(localized: "unbekannt", bundle: .main)
        return Self(
            title: String(localized: "Worktree fehlt, keine Arbeit belegt", bundle: .main),
            systemImage: "folder.badge.questionmark",
            color: CockpitSignal.workingText,
            action: .repairRestore,
            detail: String(
                localized: """
                Der Arbeitsordner dieser Worker-Kachel existiert nicht mehr. Branch \(branch) steht noch \
                auf seinem Startpunkt: \(missing.reason). Das ist keine Integration, deshalb wird nichts \
                als Erfolg gemeldet und nichts gelöscht. Stelle den Worktree wieder her oder verwirf den \
                Branch; danach schließt die Kachel von selbst.
                """,
                bundle: .main,
            ),
        )
    }

    /// Restoration pending but no restore running: the session waits for an explicit start.
    static var awaitingStart: Self {
        Self(
            title: String(localized: "Nicht gestartet", bundle: .main),
            systemImage: "pause.circle",
            color: CockpitSignal.secondary,
            action: nil,
            detail: String(localized: "Startet erst, wenn du sie über „…“ › Prozess startest.", bundle: .main),
        )
    }
}
