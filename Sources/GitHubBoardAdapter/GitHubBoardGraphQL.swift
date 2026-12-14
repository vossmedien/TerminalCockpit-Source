import CoreDomain
import Foundation
import os

/// GraphQL documents and response shapes for Projects v2 (fields documented in GitHub's
/// "Using the API to manage Projects"). GraphQL POSTs have no conditional requests; change detection
/// goes through the REST issue ETag in `GitHubBoardAdapter`.
enum GitHubBoardGraphQL {
    static let readIssue = """
    query($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) {
        issue(number: $number) {
          title
          state
          updatedAt
          subIssuesSummary { total completed }
          labels(first: 50) { nodes { name } }
          projectItems(first: 10) {
            nodes {
              id
              updatedAt
              project { id }
              fieldValues(first: 30) {
                nodes {
                  ... on ProjectV2ItemFieldSingleSelectValue { name field { ... on ProjectV2FieldCommon { name } } }
                  ... on ProjectV2ItemFieldTextValue { text field { ... on ProjectV2FieldCommon { name } } }
                  ... on ProjectV2ItemFieldNumberValue { number field { ... on ProjectV2FieldCommon { name } } }
                }
              }
            }
          }
        }
      }
    }
    """

    /// One page of the project's items (docs: "Using the API to manage Projects", cursor pagination via
    /// `pageInfo`). Content that is not an issue (draft, pull request) yields an empty object and is skipped.
    static let listItems = """
    query($project: ID!, $after: String) {
      node(id: $project) {
        ... on ProjectV2 {
          items(first: 100, after: $after) {
            pageInfo { hasNextPage endCursor }
            nodes {
              id
              updatedAt
              content {
                ... on Issue {
                  number
                  title
                  state
                  updatedAt
                  subIssuesSummary { total completed }
                  repository { nameWithOwner databaseId }
                  labels(first: 50) { nodes { name } }
                }
              }
              fieldValues(first: 30) {
                nodes {
                  ... on ProjectV2ItemFieldSingleSelectValue { name field { ... on ProjectV2FieldCommon { name } } }
                  ... on ProjectV2ItemFieldTextValue { text field { ... on ProjectV2FieldCommon { name } } }
                  ... on ProjectV2ItemFieldNumberValue { number field { ... on ProjectV2FieldCommon { name } } }
                }
              }
            }
          }
        }
      }
    }
    """

    static let readFields = """
    query($project: ID!) {
      node(id: $project) {
        ... on ProjectV2 {
          fields(first: 50) {
            nodes {
              ... on ProjectV2SingleSelectField { id name options { id name } }
              ... on ProjectV2Field { id name }
            }
          }
        }
      }
    }
    """

    struct Envelope<Payload: Decodable>: Decodable {
        var data: Payload?
        var errors: [Failure]?

        struct Failure: Decodable {
            var message: String
        }
    }

    struct IssuePayload: Decodable {
        var repository: Repository?

        struct Repository: Decodable {
            var issue: Issue?
        }

        struct SubIssuesSummary: Decodable {
            var total: Int
            var completed: Int

            var openCount: Int {
                max(0, total - completed)
            }
        }

        struct Issue: Decodable {
            var title: String
            var state: String?
            var updatedAt: String
            var subIssuesSummary: SubIssuesSummary?
            var labels: Nodes<Label>
            var projectItems: Nodes<ProjectItem>
        }

        struct Label: Decodable {
            var name: String
        }

        struct ProjectItem: Decodable {
            var id: String
            var updatedAt: String
            var project: ProjectRef
            var fieldValues: Nodes<FieldValue>
        }

        struct ProjectRef: Decodable {
            var id: String
        }

        struct FieldValue: Decodable {
            var name: String?
            var text: String?
            var number: Double?
            var field: FieldRef?
        }

        struct FieldRef: Decodable {
            var name: String?
        }
    }

    struct ItemsPayload: Decodable {
        var node: Node?

        struct Node: Decodable {
            var items: Page?
        }

        struct Page: Decodable {
            var pageInfo: PageInfo
            var nodes: [Entry]
        }

        struct PageInfo: Decodable {
            var hasNextPage: Bool
            var endCursor: String?
        }

        struct Entry: Decodable {
            var updatedAt: String
            var content: Content?
            var fieldValues: Nodes<IssuePayload.FieldValue>
        }

        struct Content: Decodable {
            var number: Int?
            var title: String?
            var state: String?
            var updatedAt: String?
            var subIssuesSummary: IssuePayload.SubIssuesSummary?
            var repository: Repository?
            var labels: Nodes<IssuePayload.Label>?
        }

        struct Repository: Decodable {
            var nameWithOwner: String
            /// Stable across a rename (#31); `nameWithOwner` is not.
            var databaseId: Int?
        }
    }

    struct Nodes<Element: Decodable>: Decodable {
        var nodes: [Element]
    }

    struct FieldsPayload: Decodable {
        var node: Node?

        struct Node: Decodable {
            var fields: Nodes<Field>?
        }

        struct Field: Decodable {
            var id: String?
            var name: String?
            var options: [Option]?
        }

        struct Option: Decodable {
            var id: String
            var name: String
        }
    }
}
