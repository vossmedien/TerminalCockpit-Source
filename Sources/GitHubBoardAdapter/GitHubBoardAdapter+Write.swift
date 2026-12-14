import CoreDomain
import Foundation

/// One field change: a value to set, or `nil` to clear.
struct BoardFieldUpdate {
    var fieldName: String
    var value: [String: Any]?
}

extension GitHubBoardAdapter {
    /// Only the cockpit-owned fields are written (plan §9.2): status, session binding and evidence.
    /// Title and text stay with the board; labels only gain the cockpit's own (`addedCockpitLabels`).
    func fieldUpdates(from old: BoardItem, to new: BoardItem) async throws -> [(
        field: ProjectField,
        update: BoardFieldUpdate,
    )] {
        var updates: [BoardFieldUpdate] = []
        if new.column != old.column {
            // TC#216: `unbekannt` stands for an option the cockpit does not know; it is never written.
            guard new.column != .unbekannt else {
                throw GitHubBoardError.missingProjectField("\(BoardFieldName.status)/\(new.column.rawValue)")
            }
            let option = try await optionID(field: BoardFieldName.status, option: new.column.rawValue)
            updates.append(BoardFieldUpdate(fieldName: BoardFieldName.status, value: ["singleSelectOptionId": option]))
        }
        updates += textUpdate(BoardFieldName.candidate, old.candidate, new.candidate)
        updates += textUpdate(BoardFieldName.deliveredIn, old.deliveredIn, new.deliveredIn)
        updates += textUpdate(
            BoardFieldName.session, GitHubBoardMapping.sessionText(old.binding),
            GitHubBoardMapping.sessionText(new.binding),
        )
        if new.reviewRound != old.reviewRound {
            updates.append(BoardFieldUpdate(fieldName: BoardFieldName.reviewRound, value: ["number": new.reviewRound]))
        }
        guard !updates.isEmpty else { return [] }
        let fields = try await projectFields()
        return try updates.map { update in
            guard let field = fields[update.fieldName] else {
                throw GitHubBoardError.missingProjectField(update.fieldName)
            }
            return (field, update)
        }
    }

    /// One GraphQL request with aliased mutations. Not transactional: a failure midway can leave some
    /// fields written; the next read shows the real state and the workflow derives the rest again.
    func applyUpdates(
        _ updates: [(field: ProjectField, update: BoardFieldUpdate)], projectItemID: String,
    ) async throws {
        var declarations = ["$project: ID!", "$item: ID!"]
        var variables: [String: Any] = ["project": configuration.projectID, "item": projectItemID]
        var mutations: [String] = []
        for (index, entry) in updates.enumerated() {
            variables["field\(index)"] = entry.field.id
            declarations.append("$field\(index): ID!")
            if let value = entry.update.value {
                variables["value\(index)"] = value
                declarations.append("$value\(index): ProjectV2FieldValue!")
                mutations.append("""
                m\(index): updateProjectV2ItemFieldValue(input: {projectId: $project, itemId: $item, \
                fieldId: $field\(index), value: $value\(index)}) { clientMutationId }
                """)
            } else {
                mutations.append("""
                m\(index): clearProjectV2ItemFieldValue(input: {projectId: $project, itemId: $item, \
                fieldId: $field\(index)}) { clientMutationId }
                """)
            }
        }
        let document = "mutation(\(declarations.joined(separator: ", "))) { \(mutations.joined(separator: " ")) }"
        let _: EmptyPayload = try await graphQL(document, variables: variables)
    }

    private func textUpdate(_ name: String, _ old: String?, _ new: String?) -> [BoardFieldUpdate] {
        guard new != old else { return [] }
        return [BoardFieldUpdate(fieldName: name, value: new.map { ["text": $0] })]
    }

    private func optionID(field: String, option: String) async throws -> String {
        guard let id = try await projectFields()[field]?.options[option] else {
            throw GitHubBoardError.missingProjectField("\(field)/\(option)")
        }
        return id
    }

    private func projectFields() async throws -> [String: ProjectField] {
        if let fieldMetadata {
            return fieldMetadata
        }
        let payload: GitHubBoardGraphQL.FieldsPayload = try await graphQL(
            GitHubBoardGraphQL.readFields, variables: ["project": configuration.projectID],
        )
        var fields: [String: ProjectField] = [:]
        for field in payload.node?.fields?.nodes ?? [] {
            guard let id = field.id, let name = field.name else { continue }
            let options = Dictionary(
                (field.options ?? []).map { ($0.name, $0.id) }, uniquingKeysWith: { first, _ in first },
            )
            fields[name] = ProjectField(id: id, options: options)
        }
        fieldMetadata = fields
        return fields
    }
}

/// Mutation responses are not read; only errors matter.
struct EmptyPayload: Decodable {
    init(from _: Decoder) throws {}
}

/// Project field names from plan §4.3.
enum BoardFieldName {
    static let status = "Status"
    static let candidate = "Kandidat"
    static let deliveredIn = "Geliefert in"
    static let session = "Session"
    static let reviewRound = "Prüfrunde"
    static let complexity = "Komplexität"
}
