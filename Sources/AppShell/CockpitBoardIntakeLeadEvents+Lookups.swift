import BoardFeature
import CoreDomain
import Foundation
import GitHubBoardAdapter
import MacIntegration

extension CockpitBoardIntakeLeadEvents {
    /// A damaged history is moved aside once, so it never holds every later step; nil while it stays.
    static func wakeHistory(in store: CockpitStateStore?) -> Set<String>? {
        switch store?.read(wakeHistoryKey) {
        case .none, .missing: return []
        case let .data(data):
            if let woken = try? JSONDecoder().decode([String].self, from: data) {
                return Set(woken)
            }
        case .unreadable: break
        }
        CockpitOrchestrationLog.logger.error("board intake: lead-event history unreadable, moving it aside")
        return store?.quarantine(wakeHistoryKey) == nil ? nil : []
    }

    /// The new reference of an issue transferred out of the intake repository, nil when it was not transferred
    /// (closed, deleted, or still in the same repository). GitHub answers a transferred issue with 301, either to
    /// `/repos/<owner>/<name>/issues/<n>` or to `/repositories/<id>/issues/<n>`; the latter is followed once,
    /// on the API host only, and its issue names the repository. An open issue that was not moved throws, so the
    /// pass waits for the listing instead of dropping it.
    static func lookupTransfer(_ issue: BoardIssueReference) async throws -> BoardIssueReference? {
        guard BoardRepositoryAllowlist([issue.repository]).allows(issue.repository), issue.number > 0 else {
            return nil
        }
        let tokenSource = KeychainBoardTokenSource()
        let moved = { (target: BoardIssueReference) in
            target.repository.lowercased() == issue.repository.lowercased() ? nil : target
        }
        var path = "/repos/\(issue.repository)/issues/\(issue.number)"
        for hop in 0 ..< 2 {
            let response = try await GitHubBoardAdapter.unredirectedGET(path, tokenSource: tokenSource)
            switch response.status {
            case 200:
                if BoardIntake.isClosedIssue(response.body) {
                    return nil
                }
                guard hop > 0, let target = BoardIntake.issueReference(in: response.body) else {
                    throw GitHubBoardError.malformedResponse
                }
                return moved(target)
            case 404, 410:
                return nil
            case 301 where hop == 0:
                let location = response.headers["location"]
                if let target = BoardIntake.transferDestination(location) {
                    return moved(target)
                }
                guard let next = BoardIntake.apiRedirectPath(location) else {
                    throw GitHubBoardError.malformedResponse
                }
                path = next
            default:
                throw GitHubBoardError.http(response.status)
            }
        }
        throw GitHubBoardError.malformedResponse
    }
}
