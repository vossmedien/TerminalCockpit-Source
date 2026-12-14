import CodexAPI
import Foundation

extension SessionCatalog {
    func reference(
        _ record: CodexSessionRecord,
        cache: AccountCache,
        scope: ProjectSessionScope,
        metadata: [CodexThreadKey: SessionPresentationMetadata],
    ) -> ProjectSessionReference? {
        guard scope.contains(record.workingDirectory) else { return nil }
        let key = CodexThreadKey(accountID: cache.account.id, threadID: record.threadID)
        return ProjectSessionReference(
            threadID: record.threadID,
            account: cache.account,
            title: Self.title(record),
            lastTask: Self.normalizedTask(record.preview),
            status: record.status,
            model: metadata[key]?.model ?? record.model,
            modelProvider: record.modelProvider,
            branch: record.branch,
            workingDirectory: record.workingDirectory,
            updatedAt: record.updatedAt,
            archived: record.archived,
            reachability: reachability(record, sourceAvailable: cache.sourceAvailable),
            reasoning: metadata[key]?.reasoning ?? record.reasoningEffort,
            permissions: metadata[key]?.permissions ?? .safeDefault,
            memory: metadata[key]?.memory ?? .disabled,
            sessionID: record.sessionID,
            forkedFromThreadID: record.forkedFromThreadID,
            parentThreadID: record.parentThreadID,
            source: record.source,
        )
    }

    static func isOrderedBefore(_ lhs: ProjectSessionReference, _ rhs: ProjectSessionReference) -> Bool {
        let lhsRank = sortRank(lhs)
        let rhsRank = sortRank(rhs)
        if lhsRank != rhsRank {
            return lhsRank < rhsRank
        }
        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt > rhs.updatedAt
        }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }
}

private extension SessionCatalog {
    func reachability(_ record: CodexSessionRecord, sourceAvailable: Bool) -> SessionReachability {
        guard sourceAvailable else { return .accountUnavailable }
        return FileManager.default.fileExists(atPath: record.workingDirectory)
            ? .available
            : .workingDirectoryUnavailable
    }

    static func title(_ record: CodexSessionRecord) -> String {
        if let name = record.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return abbreviated(name, limit: 64)
        }
        let preview = normalizedTask(record.preview)
        return preview.isEmpty ? "Session \(record.threadID.prefix(8))" : abbreviated(preview, limit: 64)
    }

    static func normalizedTask(_ text: String) -> String {
        let flattened = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(flattened.prefix(240))
    }

    static func sortRank(_ reference: ProjectSessionReference) -> Int {
        if reference.archived {
            return 90
        }
        if reference.reachability != .available {
            return 80
        }
        return switch reference.status {
        case .active: 0
        case .waitingOnApproval: 1
        case .waitingOnUserInput: 2
        case .idle: 10
        case .notLoaded: 20
        case .systemError: 30
        case .unknown: 40
        }
    }

    static func abbreviated(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return "\(text.prefix(limit - 1))…"
    }
}
