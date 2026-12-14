import MacIntegration
import ProjectFeature

/// AppShell composes the preference adapter. Templates remain passive draft text.
enum WorkRequestTemplateComposition {
    static let store = LocalWorkRequestTemplateStore()

    @MainActor static func controller() -> WorkRequestTemplateController {
        .init(persistence: store)
    }
}
