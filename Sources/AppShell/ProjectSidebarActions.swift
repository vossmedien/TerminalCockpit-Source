import PersistenceAPI

struct ProjectSidebarActions {
    let edit: (PersistedProject) -> Void
    let remove: (PersistedProject) -> Void
    let repair: (PersistedProject) -> Void
    let reveal: (PersistedProject) -> Void
    let openInIDE: (PersistedProject) -> Void
    let chooseIDE: () -> Void
}
