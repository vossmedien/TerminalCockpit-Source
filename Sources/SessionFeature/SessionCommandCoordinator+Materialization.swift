import CodexAPI
import CoreDomain
import Foundation
import MemoryFeature

public extension SessionCommandCoordinator {
    func start(
        accountID: AccountID,
        workingDirectory: URL,
        model: String? = nil,
        reasoningEffort: String? = nil,
        permissions: SessionPermissionConfiguration = .safeDefault,
        memory: MemoryPackConfiguration = .disabled,
    ) async throws -> CodexSessionLaunch {
        try requireProjectWork(accountID: accountID)
        let commander = try commander(for: accountID)
        let startedAt = Date()
        let baseline = try await commander.sessionsForMaterialization(limit: 200)
        return try await launch(
            threadID: nil,
            title: String(localized: "Neue Session", bundle: .main),
            model: model,
            reasoningEffort: reasoningEffort,
            permissions: permissions,
            memory: memory,
            workingDirectory: workingDirectory,
            commander: commander,
            materialization: CodexSessionMaterialization(
                baselineThreadIDs: Set(baseline.map(\.threadID)),
                startedAt: startedAt,
            ),
        )
    }

    func discoverMaterializedSession(
        for launch: CodexSessionLaunch,
        excluding boundThreadIDs: Set<String>,
    ) async throws -> CodexCreatedSession? {
        guard launch.threadID == nil, let materialization = launch.materialization else { return nil }
        let commander = try commander(for: launch.account.id)
        let excluded = materialization.baselineThreadIDs.union(boundThreadIDs)
        let expectedDirectory = canonicalPath(launch.workingDirectory)
        let earliestCreation = materialization.startedAt.addingTimeInterval(-2)
        let candidates = try await commander.sessionsForMaterialization(limit: 200).filter {
            !excluded.contains($0.threadID)
                && canonicalPath(URL(fileURLWithPath: $0.workingDirectory, isDirectory: true)) == expectedDirectory
                && $0.createdAt >= earliestCreation
        }
        guard let record = candidates.min(by: {
            abs($0.createdAt.timeIntervalSince(materialization.startedAt))
                < abs($1.createdAt.timeIntervalSince(materialization.startedAt))
        }) else { return nil }
        return CodexCreatedSession(
            threadID: record.threadID,
            name: record.name,
            workingDirectory: launch.workingDirectory,
            model: launch.model,
        )
    }
}

private extension SessionCommandCoordinator {
    func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}
