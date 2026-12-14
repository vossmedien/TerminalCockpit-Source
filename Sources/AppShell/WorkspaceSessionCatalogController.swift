import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import Observation
import PersistenceAPI
import SessionFeature

@MainActor
@Observable
final class WorkspaceSessionCatalogController {
    enum State: Equatable {
        case unavailable
        case loading
        case loaded
        case partialFailure
    }

    private let catalog: SessionCatalog?
    private var snapshots: [String: ProjectSessionCatalogSnapshot] = [:]
    private var referencesByPath: [String: [CodexThreadKey: ProjectSessionReference]] = [:]
    private var referencesByKey: [CodexThreadKey: ProjectSessionReference] = [:]
    private var operationGeneration: UInt64 = 0
    private(set) var state: State
    private(set) var failures: [SessionCatalogFailure] = []

    init(catalog: SessionCatalog?) {
        self.catalog = catalog
        state = catalog == nil ? .unavailable : .loading
    }

    func load(
        for sessions: [WorkspaceSession],
        projectPaths: [String] = [],
        persistedReferences: [PersistedSessionReference] = [],
        forceRefresh: Bool = false,
    ) async {
        let generation = beginOperation()
        guard let catalog else {
            state = .unavailable
            return
        }
        state = .loading
        guard await catalog.hasSources else {
            markUnavailableIfCurrent(generation: generation)
            return
        }
        guard generation == operationGeneration else { return }
        var loadedSnapshots: [String: ProjectSessionCatalogSnapshot] = [:]
        var loadedFailures: [SessionCatalogFailure] = []
        let metadata = presentationMetadata(from: persistedReferences)
        let paths = Array(Set(sessions.map(\.path) + projectPaths))
        for (index, path) in paths.enumerated() {
            let projectURL = URL(fileURLWithPath: path, isDirectory: true)
            let snapshot = if index == paths.startIndex {
                await catalog.sessions(
                    forProjectAt: projectURL,
                    metadata: metadata,
                    forceRefresh: forceRefresh,
                )
            } else {
                await catalog.cachedSessions(forProjectAt: projectURL, metadata: metadata)
            }
            guard generation == operationGeneration else { return }
            loadedSnapshots[path] = snapshot
            loadedFailures.append(contentsOf: snapshot.failures)
        }
        guard generation == operationGeneration else { return }
        for (path, snapshot) in loadedSnapshots {
            snapshots[path] = snapshot
        }
        rebuildReferenceIndexes()
        failures = uniqueFailures(loadedFailures)
        state = failures.isEmpty ? .loaded : .partialFailure
    }

    @discardableResult
    func refreshAccount(
        _ account: CodexAccountDescriptor,
        for sessions: [WorkspaceSession],
        projectPaths: [String] = [],
        persistedReferences: [PersistedSessionReference] = [],
    ) async -> WorkspaceSessionAccountRefreshResult {
        let generation = beginOperation()
        guard let catalog else {
            state = .unavailable
            return .superseded
        }
        let previousState = state
        let previousFailures = failures
        state = .loading
        let metadata = presentationMetadata(from: persistedReferences)
        let projects = projectURLs(for: sessions, projectPaths: projectPaths)
        let refresh = await catalog.refresh(account: account)
        guard generation == operationGeneration else { return .superseded }
        guard refresh.wasApplied else {
            handleUnappliedRefresh(
                refresh,
                accountID: account.id,
                previousState: previousState,
                previousFailures: previousFailures,
            )
            return .superseded
        }
        guard let refreshedSnapshots = await catalog.cachedSessions(
            forProjectsAt: projects,
            metadata: metadata,
            confirming: refresh,
        ) else {
            restore(state: previousState, failures: previousFailures)
            return .superseded
        }
        guard generation == operationGeneration else { return .superseded }
        return applyRefresh(
            refresh,
            accountID: account.id,
            snapshots: refreshedSnapshots,
            previousFailures: previousFailures,
        )
    }

    func entries(for path: String) -> [ProjectSessionReference] {
        snapshots[path]?.sessions ?? []
    }

    /// Original snapshot timestamp and cache provenance; callers must not label publication time as a read.
    func diagnosticSnapshot(for path: String) -> ProjectSessionCatalogSnapshot? {
        snapshots[path]
    }

    func reference(for key: CodexThreadKey) -> ProjectSessionReference? {
        referencesByKey[key]
    }

    func reference(for session: WorkspaceSession) -> ProjectSessionReference? {
        guard let threadID = session.threadID else { return nil }
        let key = CodexThreadKey(accountID: session.effectiveHistoryAccountID, threadID: threadID)
        let reference = referencesByPath[session.path]?[key] ?? referencesByKey[key]
        return reference?.authenticated(as: .init(id: session.accountID, name: session.account))
    }
}

private extension WorkspaceSessionCatalogController {
    func applyRefresh(
        _ refresh: SessionCatalog.AccountRefreshResult,
        accountID: AccountID,
        snapshots refreshedSnapshots: [String: ProjectSessionCatalogSnapshot],
        previousFailures: [SessionCatalogFailure],
    ) -> WorkspaceSessionAccountRefreshResult {
        for (path, snapshot) in refreshedSnapshots {
            snapshots[path] = snapshot
        }
        rebuildReferenceIndexes()
        failures = mergedFailures(replacing: accountID, with: refresh.failures, previous: previousFailures)
        state = failures.isEmpty ? .loaded : .partialFailure
        let references = Dictionary(
            refreshedSnapshots.values
                .flatMap(\.sessions)
                .filter { $0.account.id == accountID }
                .map { ($0.id, $0) },
            uniquingKeysWith: { current, candidate in
                current.archived && !candidate.archived ? candidate : current
            },
        )
        return WorkspaceSessionAccountRefreshResult(
            isFreshSuccess: refresh.isFreshSuccess,
            references: references,
        )
    }

    func projectURLs(
        for sessions: [WorkspaceSession],
        projectPaths: [String],
    ) -> [String: URL] {
        Dictionary(
            uniqueKeysWithValues: Set(sessions.map(\.path) + projectPaths).map { path in
                (path, URL(fileURLWithPath: path, isDirectory: true))
            },
        )
    }

    private func presentationMetadata(
        from persistedReferences: [PersistedSessionReference],
    ) -> [CodexThreadKey: SessionPresentationMetadata] {
        Dictionary(
            persistedReferences.compactMap { reference -> (CodexThreadKey, SessionPresentationMetadata)? in
                guard let threadID = reference.threadID else { return nil }
                let key = CodexThreadKey(accountID: reference.effectiveHistoryAccountID, threadID: threadID)
                return (
                    key,
                    SessionPresentationMetadata(
                        model: reference.model,
                        reasoning: reference.reasoning,
                        permissions: reference.permissions,
                        memory: reference.memory,
                    ),
                )
            },
            uniquingKeysWith: { current, _ in current },
        )
    }

    private func beginOperation() -> UInt64 {
        operationGeneration &+= 1
        return operationGeneration
    }

    private func markUnavailableIfCurrent(generation: UInt64) {
        guard generation == operationGeneration else { return }
        snapshots.removeAll()
        referencesByPath.removeAll()
        referencesByKey.removeAll()
        failures = []
        state = .unavailable
    }

    private func rebuildReferenceIndexes() {
        var indexedPaths: [String: [CodexThreadKey: ProjectSessionReference]] = [:]
        var indexedReferences: [CodexThreadKey: ProjectSessionReference] = [:]
        for (path, snapshot) in snapshots {
            var pathReferences: [CodexThreadKey: ProjectSessionReference] = [:]
            for reference in snapshot.sessions {
                pathReferences[reference.id] = pathReferences[reference.id] ?? reference
                indexedReferences[reference.id] = indexedReferences[reference.id] ?? reference
            }
            indexedPaths[path] = pathReferences
        }
        referencesByPath = indexedPaths
        referencesByKey = indexedReferences
    }

    private func restore(state previousState: State, failures previousFailures: [SessionCatalogFailure]) {
        state = previousState == .loading
            ? (previousFailures.isEmpty ? .loaded : .partialFailure)
            : previousState
        failures = previousFailures
    }

    private func handleUnappliedRefresh(
        _ refresh: SessionCatalog.AccountRefreshResult,
        accountID: AccountID,
        previousState: State,
        previousFailures: [SessionCatalogFailure],
    ) {
        guard !refresh.failures.isEmpty else {
            restore(state: previousState, failures: previousFailures)
            return
        }
        failures = mergedFailures(replacing: accountID, with: refresh.failures, previous: previousFailures)
        state = failures.isEmpty ? .loaded : .partialFailure
    }

    private func mergedFailures(
        replacing accountID: AccountID,
        with replacements: [SessionCatalogFailure],
        previous: [SessionCatalogFailure],
    ) -> [SessionCatalogFailure] {
        uniqueFailures(previous.filter { $0.account.id != accountID } + replacements)
    }

    private func uniqueFailures(_ failures: [SessionCatalogFailure]) -> [SessionCatalogFailure] {
        Dictionary(
            failures.map { ($0.account.id, $0) },
            uniquingKeysWith: { _, latest in latest },
        )
        .values
        .sorted { $0.account.name.localizedStandardCompare($1.account.name) == .orderedAscending }
    }
}
