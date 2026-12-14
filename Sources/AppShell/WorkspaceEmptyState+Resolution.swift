import Foundation

extension WorkspaceEmptyState {
    static func resolve(
        sessions: [WorkspaceSession],
        destination: SidebarDestination,
        query: String,
        projectName: String?,
        hasProjects: Bool = false,
        hasClosedSessions: Bool = false,
        hasConfiguredAccount: Bool = false,
        hasSignedInAccount: Bool = false,
        canTargetProject: Bool = false,
    ) -> Self {
        if let searchResult = searchResult(for: query) {
            return searchResult
        }

        switch destination {
        case .allProjects, .agents, .history:
            return allProjectsState(
                hasSessions: !sessions.isEmpty,
                hasProjects: hasProjects,
                hasClosedSessions: hasClosedSessions,
                hasConfiguredAccount: hasConfiguredAccount,
                hasSignedInAccount: hasSignedInAccount,
                canTargetProject: canTargetProject,
            )
        case .favorites:
            return Self(
                title: String(localized: "Keine Favoriten", bundle: .main),
                symbol: "star",
                message: String(
                    localized: "Favoriten werden erst angezeigt, sobald die Funktion aktiviert ist.",
                    bundle: .main,
                ),
                primaryAction: nil,
                secondaryAction: nil,
            )
        case .recent:
            return recentState(
                hasProjects: hasProjects,
                hasSignedInAccount: hasSignedInAccount,
                canTargetProject: canTargetProject,
            )
        case .project:
            return projectState(
                projectName: projectName,
                hasClosedSessions: hasClosedSessions,
                hasConfiguredAccount: hasConfiguredAccount,
                hasSignedInAccount: hasSignedInAccount,
            )
        }
    }
}

private extension WorkspaceEmptyState {
    static func recentState(
        hasProjects: Bool,
        hasSignedInAccount: Bool,
        canTargetProject: Bool,
    ) -> Self {
        let primaryAction: WorkspaceEmptyStateAction? = if !hasProjects {
            .addProject
        } else if !hasSignedInAccount {
            .manageAccounts
        } else if canTargetProject {
            .browseSessions
        } else {
            nil
        }
        return Self(
            title: String(localized: "Noch keine zuletzt verwendeten Sessions", bundle: .main),
            symbol: "clock",
            message: String(localized: "Sobald du eine Session öffnest, erscheint sie hier.", bundle: .main),
            primaryAction: primaryAction,
            secondaryAction: primaryAction == .browseSessions ? .newSession : nil,
        )
    }

    private static func allProjectsState(
        hasSessions: Bool,
        hasProjects: Bool,
        hasClosedSessions: Bool,
        hasConfiguredAccount: Bool,
        hasSignedInAccount: Bool,
        canTargetProject: Bool,
    ) -> Self {
        guard hasProjects else {
            return Self(
                title: String(localized: "Noch keine Projekte", bundle: .main),
                symbol: "folder.badge.plus",
                message: String(
                    localized: "Füge einen Projektordner hinzu. Danach kannst du darin einen Codex-Thread öffnen.",
                    bundle: .main,
                ),
                primaryAction: .addProject,
                secondaryAction: nil,
            )
        }
        let action = recoveryAction(
            hasConfiguredAccount: hasConfiguredAccount,
            hasSignedInAccount: hasSignedInAccount,
            canTargetProject: canTargetProject,
        )
        return Self(
            title: hasSessions
                ? String(localized: "Keine Sessions sichtbar", bundle: .main)
                : hasClosedSessions
                ? String(localized: "Keine offenen Sessions", bundle: .main)
                : String(localized: "Noch keine Sessions", bundle: .main),
            symbol: "terminal",
            message: hasSessions
                ? String(localized: "Wähle ein anderes Projekt oder lösche den Suchfilter.", bundle: .main)
                : allProjectsMessage(
                    hasClosedSessions: hasClosedSessions,
                    hasSignedInAccount: hasSignedInAccount,
                    canTargetProject: canTargetProject,
                ),
            primaryAction: action,
            secondaryAction: canTargetProject ? .browseSessions : nil,
            tertiaryAction: canTargetProject ? (action == .newSession ? .manageAccounts : .newSession) : nil,
        )
    }

    private static func projectState(
        projectName: String?,
        hasClosedSessions: Bool,
        hasConfiguredAccount: Bool,
        hasSignedInAccount: Bool,
    ) -> Self {
        let name = projectName ?? String(localized: "diesem Projekt", bundle: .main)
        let action = recoveryAction(
            hasConfiguredAccount: hasConfiguredAccount,
            hasSignedInAccount: hasSignedInAccount,
            canTargetProject: true,
        )
        return Self(
            title: hasClosedSessions
                ? String(localized: "Keine offene Session in diesem Projekt", bundle: .main)
                : String(localized: "Keine Sessions in diesem Projekt", bundle: .main),
            symbol: hasSignedInAccount ? "terminal" : "person.badge.key",
            message: hasSignedInAccount
                ? hasClosedSessions
                ? String(
                    localized: "Öffne eine geschlossene Kachel oder starte eine weitere Session in \(name).",
                    bundle: .main,
                )
                : String(
                    localized: "Öffne einen vorhandenen Codex-Thread oder starte eine neue Session in \(name).",
                    bundle: .main,
                )
                : hasConfiguredAccount
                ? String(
                    localized: "Die eingerichtete Anmeldung benötigt Aufmerksamkeit, bevor \(name) Codex starten kann.",
                    bundle: .main,
                )
                : String(
                    localized: "Richte zuerst ein isoliertes Codex-Accountprofil für \(name) ein.",
                    bundle: .main,
                ),
            primaryAction: action,
            secondaryAction: .browseSessions,
            tertiaryAction: action == .newSession ? .manageAccounts : .newSession,
        )
    }

    private static func recoveryAction(
        hasConfiguredAccount: Bool,
        hasSignedInAccount: Bool,
        canTargetProject: Bool,
    ) -> WorkspaceEmptyStateAction? {
        guard hasConfiguredAccount, hasSignedInAccount else { return .manageAccounts }
        return canTargetProject ? .newSession : nil
    }

    private static func allProjectsMessage(
        hasClosedSessions: Bool,
        hasSignedInAccount: Bool,
        canTargetProject: Bool,
    ) -> String {
        if !hasSignedInAccount {
            return String(
                localized: "Öffne Accounts & Anmeldung und repariere den Codex-Zugang für deine Projekte.",
                bundle: .main,
            )
        }
        if hasClosedSessions {
            return String(
                localized: "Öffne eine geschlossene Kachel oder wähle ein Projekt für eine neue Session.",
                bundle: .main,
            )
        }
        return canTargetProject
            ? String(
                localized: "Öffne einen vorhandenen Codex-Thread oder konfiguriere die erste Session.",
                bundle: .main,
            )
            : String(
                localized: "Wähle links ein Projekt, um einen Thread zu öffnen oder eine neue Session zu starten.",
                bundle: .main,
            )
    }

    private static func searchResult(for query: String) -> Self? {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return nil }
        return Self(
            title: String(localized: "Keine passenden Sessions", bundle: .main),
            symbol: "magnifyingglass",
            message: String(
                localized:
                "Für „\(trimmedQuery)“ wurde in Projekt- und Sessionnamen nichts gefunden.",
                bundle: .main,
            ),
            primaryAction: nil,
            secondaryAction: nil,
        )
    }
}
