import Foundation

/// Reusable drafting text. Session identity, authority, source material and results are never copied.
public struct WorkRequestTemplate: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var writeBoundaries: [String]
    public var acceptanceCriteria: [String]
    public var expectedReturn: String

    public init(
        id: UUID = UUID(), name: String, writeBoundaries: [String],
        acceptanceCriteria: [String], expectedReturn: String,
    ) {
        self.id = id
        self.name = name
        self.writeBoundaries = writeBoundaries
        self.acceptanceCriteria = acceptanceCriteria
        self.expectedReturn = expectedReturn
    }

    public func validated() throws -> Self {
        var value = self
        value.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.writeBoundaries = try normalized(writeBoundaries)
        value.acceptanceCriteria = try normalized(acceptanceCriteria)
        value.expectedReturn = expectedReturn.trimmingCharacters(in: .whitespacesAndNewlines)
        guard valid(value.name, limit: 100), valid(value.expectedReturn, limit: 2000) else {
            throw WorkRequestTemplateError.invalidTemplate
        }
        return value
    }

    private func normalized(_ lines: [String]) throws -> [String] {
        let values = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !values.isEmpty, values.count <= 12, values.allSatisfy({ valid($0, limit: 1000) }) else {
            throw WorkRequestTemplateError.invalidTemplate
        }
        return values
    }

    private func valid(_ text: String, limit: Int) -> Bool {
        !text.isEmpty && text.count <= limit && text.utf8.count <= limit * 4 && !text.utf8.contains(0)
    }
}

public struct WorkRequestTemplateSnapshot: Codable, Equatable, Sendable {
    public let revision: Int
    public let templates: [WorkRequestTemplate]

    public init(revision: Int = 0, templates: [WorkRequestTemplate] = []) {
        self.revision = revision
        self.templates = templates
    }

    public func validated() throws -> Self {
        guard revision >= 0, templates.count <= 64, Set(templates.map(\.id)).count == templates.count else {
            throw WorkRequestTemplateError.invalidStore
        }
        return try .init(revision: revision, templates: templates.map { try $0.validated() })
    }
}

public enum WorkRequestTemplateError: Error, Equatable, Sendable {
    case invalidTemplate, invalidStore, unreadableStore, revisionConflict, storeFull
}

/// Preferences only. Saving or selecting a template never creates or dispatches an instruction.
public protocol WorkRequestTemplatePersistence: Sendable {
    func loadTemplates() async throws -> WorkRequestTemplateSnapshot
    func saveTemplates(_ snapshot: WorkRequestTemplateSnapshot, expectedRevision: Int) async throws
}
