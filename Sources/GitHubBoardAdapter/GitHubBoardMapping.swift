import CoreDomain
import Foundation
import os

/// What one full read yields: the cockpit's item plus the ids needed to write it.
struct ResolvedBoardItem {
    var item: BoardItem
    var projectItemID: String
}

enum GitHubBoardMapping {
    static let sessionSeparator: Character = "|"

    static func resolve(
        _ issue: GitHubBoardGraphQL.IssuePayload.Issue, reference: BoardIssueReference, projectID: String,
    ) throws -> ResolvedBoardItem {
        guard let projectItem = issue.projectItems.nodes.first(where: { $0.project.id == projectID }) else {
            throw BoardPortError.notFound(reference)
        }
        let item = item(
            reference: reference, title: issue.title, issueUpdatedAt: issue.updatedAt,
            labels: issue.labels.nodes, projectItemUpdatedAt: projectItem.updatedAt,
            fieldValues: projectItem.fieldValues.nodes, closed: issue.state == "CLOSED",
            openSubIssues: issue.subIssuesSummary?.openCount ?? 0,
        )
        return ResolvedBoardItem(item: item, projectItemID: projectItem.id)
    }

    /// Issues of `listItems` entries that `allows` admits (checked before mapping); non-issues are skipped, a foreign
    /// status stays listed in `unbekannt` (TC#216). A closed issue is listed only in a done column or in "Umgesetzt",
    /// which a "Fixes #N" closes before its journey (TC#280); elsewhere the board slot moves it (TC#188).
    static func items(
        from entries: [GitHubBoardGraphQL.ItemsPayload.Entry], allows: (BoardIssueReference, Int?) -> Bool,
    ) -> [BoardItem] {
        listed(from: entries, allows: allows).filter { !$0.isClosed || $0.column.isDone || $0.column == .umgesetzt }
    }

    /// TC#188: the closed issues `items` leaves out, whoever closed them; never a foreign option's (TC#216).
    static func closedOutsideDone(
        from entries: [GitHubBoardGraphQL.ItemsPayload.Entry], allows: (BoardIssueReference, Int?) -> Bool,
    ) -> [BoardItem] {
        listed(from: entries, allows: allows).filter {
            $0.isClosed && !$0.column.isDone && ![.umgesetzt, .unbekannt].contains($0.column)
        }
    }

    private static func listed(
        from entries: [GitHubBoardGraphQL.ItemsPayload.Entry], allows: (BoardIssueReference, Int?) -> Bool,
    ) -> [BoardItem] {
        entries.compactMap { entry in
            guard let content = entry.content, let number = content.number, let title = content.title,
                  let repository = content.repository?.nameWithOwner, let issueUpdatedAt = content.updatedAt
            else { return nil }
            let reference = BoardIssueReference(repository: repository, number: number)
            guard allows(reference, content.repository?.databaseId) else { return nil }
            return item(
                reference: reference, title: title,
                issueUpdatedAt: issueUpdatedAt, labels: content.labels?.nodes ?? [],
                projectItemUpdatedAt: entry.updatedAt, fieldValues: entry.fieldValues.nodes,
                closed: content.state == "CLOSED",
                openSubIssues: content.subIssuesSummary?.openCount ?? 0,
            )
        }
    }

    private static func item(
        reference: BoardIssueReference, title: String, issueUpdatedAt: String,
        labels: [GitHubBoardGraphQL.IssuePayload.Label], projectItemUpdatedAt: String,
        fieldValues: [GitHubBoardGraphQL.IssuePayload.FieldValue], closed: Bool,
        openSubIssues: Int = 0,
    ) -> BoardItem {
        func value(_ field: String) -> GitHubBoardGraphQL.IssuePayload.FieldValue? {
            fieldValues.first { $0.field?.name == field }
        }
        var column = BoardColumn.eingang
        var unknownStatus: String?
        if let name = value(BoardFieldName.status)?.name {
            // TC#216: one foreign option must not fail the board or drop the item; it shows as `unbekannt`.
            column = BoardColumn(rawValue: name).flatMap { $0 == .unbekannt ? nil : $0 } ?? .unbekannt
            unknownStatus = column == .unbekannt ? name : nil
        }
        if unknownStatus != nil {
            log.warning("board item \(reference.text, privacy: .public) has an unknown status option")
        }
        return BoardItem(
            reference: reference, title: title, column: column, labels: Set(labels.map(\.name)),
            revision: issueUpdatedAt + "|" + projectItemUpdatedAt,
            binding: binding(from: value(BoardFieldName.session)?.text),
            candidate: value(BoardFieldName.candidate)?.text,
            deliveredIn: value(BoardFieldName.deliveredIn)?.text,
            reviewRound: Int(value(BoardFieldName.reviewRound)?.number ?? 0),
            complexity: value(BoardFieldName.complexity)?.name, unknownStatus: unknownStatus, isClosed: closed,
            openSubIssues: openSubIssues,
        )
    }

    private static let log = Logger(subsystem: "TerminalCockpit", category: "GitHubBoard")

    static func sessionText(_ binding: BoardWorkBinding?) -> String? {
        binding.map { "\($0.delegationID)\(sessionSeparator)\($0.sessionID)" }
    }

    private static func binding(from text: String?) -> BoardWorkBinding? {
        guard let text else { return nil }
        let parts = text.split(separator: sessionSeparator, maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        return BoardWorkBinding(delegationID: parts[0], sessionID: parts[1])
    }
}
