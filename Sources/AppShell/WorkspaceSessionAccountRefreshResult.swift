import CodexAPI
import SessionFeature

struct WorkspaceSessionAccountRefreshResult: Sendable {
    let isFreshSuccess: Bool
    let references: [CodexThreadKey: ProjectSessionReference]

    static let superseded = WorkspaceSessionAccountRefreshResult(
        isFreshSuccess: false,
        references: [:],
    )

    func reference(for key: CodexThreadKey) -> ProjectSessionReference? {
        references[key]
    }
}
