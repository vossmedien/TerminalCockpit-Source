import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation

extension CodexOrchestrationRuntime {
    static func isDirectSubagent(_ child: ThreadRecord, of parentThreadID: String) -> Bool {
        child.parentThreadId == parentThreadID
    }

    func registerObservedSubagents(
        _ collection: OrchestrationSubagentCollection?, parentThreadID: String, accountID: AccountID,
    ) {
        for child in collection?.items ?? [] {
            observedSubagentParents[.init(accountID: accountID, threadID: child.threadID)] = parentThreadID
        }
    }

    func loadSubagents(
        client: CodexAppServerClient,
        parentThreadID: String,
    ) async -> OrchestrationSubagentCollection? {
        do {
            let page = try await client.request(
                method: "thread/list",
                params: ThreadListParams(
                    limit: 17,
                    parentThreadId: parentThreadID,
                    sourceKinds: ThreadListParams.allSourceKinds,
                    useStateDbOnly: true,
                    sortDirection: "desc",
                    sortKey: "updated_at",
                ),
                as: ThreadListResult.self,
                timeout: .seconds(3),
            )
            let children = page.data.filter { $0.parentThreadId == parentThreadID }
            return .init(
                items: children.prefix(16).map {
                    .init(
                        threadID: $0.id,
                        status: Self.statusString($0.status) ?? "unknown",
                        name: $0.name.map { String($0.prefix(120)) },
                        preview: $0.preview.isEmpty ? nil : String($0.preview.prefix(160)),
                        model: $0.model.map { String($0.prefix(120)) },
                        reasoningEffort: $0.reasoningEffort.map { String($0.prefix(40)) },
                        updatedAt: Date(timeIntervalSince1970: TimeInterval($0.updatedAt)),
                        nickname: $0.agentNickname.map { String($0.prefix(60)) },
                        role: $0.agentRole.map { String($0.prefix(60)) },
                    )
                },
                hasMore: page.nextCursor != nil || children.count > 16,
            )
        } catch {
            return nil
        }
    }
}
