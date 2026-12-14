import Combine
import Foundation

@MainActor
public final class WorkRequestTemplateController: ObservableObject {
    @Published public private(set) var templates: [WorkRequestTemplate] = []
    @Published public private(set) var isLoading = false
    @Published public private(set) var isSaving = false
    private let persistence: any WorkRequestTemplatePersistence
    private var snapshot: WorkRequestTemplateSnapshot?

    public init(persistence: any WorkRequestTemplatePersistence) {
        self.persistence = persistence
    }

    public func load() async throws {
        guard !isLoading, !isSaving else { return }
        isLoading = true
        defer { isLoading = false }
        let loaded = try await persistence.loadTemplates().validated()
        snapshot = loaded
        templates = loaded.templates
    }

    public func save(_ template: WorkRequestTemplate) async throws {
        guard !isLoading, !isSaving, let snapshot else { throw WorkRequestTemplateError.unreadableStore }
        let template = try template.validated()
        var updated = snapshot.templates
        if let index = updated.firstIndex(where: { $0.id == template.id }) {
            updated[index] = template
        } else {
            guard updated.count < 64 else { throw WorkRequestTemplateError.storeFull }
            updated.append(template)
        }
        guard snapshot.revision < Int.max else { throw WorkRequestTemplateError.invalidStore }
        let next = WorkRequestTemplateSnapshot(revision: snapshot.revision + 1, templates: updated)
        isSaving = true
        defer { isSaving = false }
        try await persistence.saveTemplates(next, expectedRevision: snapshot.revision)
        self.snapshot = next
        templates = next.templates
    }
}
