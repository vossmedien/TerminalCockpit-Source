import Foundation

/// Adapter failures. Descriptions never contain the token, request headers or issue content.
public enum GitHubBoardError: Error, Equatable, Sendable, CustomStringConvertible {
    case repositoryNotAllowed(String)
    case tokenUnavailable
    /// 401: GitHub rejects the token itself (expired, revoked); only this may replace it (TC#95).
    case unauthorized
    /// 403 without an exhausted rate limit: missing scope, SSO or a secondary limit; the token stays.
    case forbidden
    case rateLimited
    case http(Int)
    case graphQL(String)
    case malformedResponse
    case missingProjectField(String)
    case secretInPayload
    /// The issue exists (number) but is not on the board; do not create it again.
    case issueNotOnBoard(Int)

    public var description: String {
        switch self {
        case let .repositoryNotAllowed(name): "repository not allowed: \(name)"
        case .tokenUnavailable: "board token unavailable"
        case .unauthorized: "board token rejected"
        case .forbidden: "board token lacks access"
        case .rateLimited: "github rate limit reached"
        case let .http(status): "github http status \(status)"
        case let .graphQL(message): "github graphql error: \(message)"
        case .malformedResponse: "unexpected github response"
        case let .missingProjectField(name): "project field or option missing: \(name)"
        case .secretInPayload: "payload contains the board token"
        case let .issueNotOnBoard(number): "issue #\(number) created but not on the board"
        }
    }
}

extension GitHubBoardError: LocalizedError {
    public var errorDescription: String? {
        description
    }
}
