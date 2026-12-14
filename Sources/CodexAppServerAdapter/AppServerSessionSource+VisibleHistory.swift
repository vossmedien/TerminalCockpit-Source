import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import Foundation

public extension AppServerSessionSource {
    func readVisibleHistoryPage(
        threadID: String, cursor: CodexVisibleHistoryCursor?,
    ) async throws -> CodexVisibleHistoryPage {
        guard cursor == nil || cursor?.reader != .claude else { throw CodexVisibleHistoryError.invalidPagination }
        if cursor?.reader == .rollout {
            return try await readRolloutHistoryPage(threadID: threadID, cursor: cursor)
        }
        do {
            let page = try await appServerConnection().listThreadItems(
                threadID: threadID, cursor: cursor?.value, limit: 8, sortDirection: .descending,
            )
            return try Self.visibleHistoryPage(page, cursor: cursor?.value)
        } catch let error as CodexAppServerError {
            guard Self.requiresVisibleHistoryFallback(error), cursor == nil else { throw error }
            // A retained older backend may lack paging despite the installed CLI version. Read its
            // exact native rollout in bounded pages; never restart it or resume the thread here.
            return try await readRolloutHistoryPage(threadID: threadID, cursor: nil)
        }
    }
}

extension AppServerSessionSource {
    static func requiresVisibleHistoryFallback(_ error: CodexAppServerError) -> Bool {
        if case let .server(code, _) = error {
            return code == -32601
        }
        if case .frameTooLarge = error {
            return true
        }
        return false
    }

    /// A display/status fallback. Native item and plan proofs remain unavailable; callers see
    /// bounded visible messages and explicit incomplete coverage instead of an invented empty turn.
    func readBoundedVisibleHandoffContext(
        threadID: String, limits: CodexHandoffLimits,
    ) async throws -> CodexHandoffContext {
        do {
            return try await Self.boundedVisibleContext(
                pages: readVisibleHandoffPages(threadID: threadID, limits: limits, useRollout: false),
                limits: limits,
            )
        } catch let error as CodexAppServerError where Self.requiresVisibleHistoryFallback(error) {
            // A later native page can fail after an earlier one succeeded. Restart at the same
            // thread's rollout so page cursors and coverage come from one reader only.
            return try await Self.boundedVisibleContext(
                pages: readVisibleHandoffPages(threadID: threadID, limits: limits, useRollout: true),
                limits: limits,
            )
        }
    }

    private func readVisibleHandoffPages(
        threadID: String, limits: CodexHandoffLimits, useRollout: Bool,
    ) async throws -> [CodexVisibleHistoryPage] {
        var cursor: CodexVisibleHistoryCursor?
        var pages: [CodexVisibleHistoryPage] = []
        var count = 0
        for _ in 0 ..< 4 {
            let page = if useRollout {
                try await readRolloutHistoryPage(threadID: threadID, cursor: cursor)
            } else {
                try await readVisibleHistoryPage(threadID: threadID, cursor: cursor)
            }
            pages.append(page)
            count += page.entries.count
            cursor = page.nextCursor
            if count >= limits.maximumMessages || cursor == nil {
                break
            }
        }
        return pages
    }

    static func boundedVisibleContext(
        pages: [CodexVisibleHistoryPage], limits: CodexHandoffLimits,
    ) -> CodexHandoffContext {
        let messages = pages.reversed().flatMap { $0.entries.map(\.message) }
        var selected: [CodexVisibleMessage] = []
        var characters = 0
        for message in messages.reversed() where selected.count < limits.maximumMessages {
            let remaining = limits.maximumCharacters - characters
            guard remaining > 0 else { break }
            let clipped = String(message.text.prefix(remaining))
            selected.append(.init(role: message.role, text: clipped, id: message.id))
            characters += clipped.count
        }
        return .init(
            visibleHistory: selected.reversed(), goal: nil, lastPlan: nil,
            omittedMessageCount: max(0, messages.count - selected.count),
            coverage: .init(
                hasEarlierTurns: true,
                truncatedMessageCount: selected.enumerated().filter {
                    $0.element.text != messages[messages.count - $0.offset - 1].text
                }.count,
            ),
        )
    }

    static func visibleHistoryPage(_ page: ThreadItemsListResult, cursor: String?) throws -> CodexVisibleHistoryPage {
        if let next = page.nextCursor, next.isEmpty || next == cursor {
            throw CodexVisibleHistoryError.invalidPagination
        }
        let extractor = HandoffContextExtractor(limits: .init())
        var ids = Set<String>()
        let entries = try page.data.reversed().compactMap { entry -> CodexVisibleHistoryEntry? in
            guard !entry.turnId.isEmpty, let id = entry.item.objectValue?["id"]?.stringValue,
                  !id.isEmpty, ids.insert(id).inserted else { throw CodexVisibleHistoryError.invalidPagination }
            guard let message = extractor.visibleMessage(entry.item) else { return nil }
            let recordedAt = entry.startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            return .init(message: message, recordedAt: recordedAt)
        }
        return .init(entries: entries, nextCursor: page.nextCursor.map { .init(reader: .native, value: $0) })
    }

    private func readRolloutHistoryPage(
        threadID: String, cursor: CodexVisibleHistoryCursor?,
    ) async throws -> CodexVisibleHistoryPage {
        let thread = try await appServerConnection().readThread(id: threadID, includeTurns: false).thread
        guard thread.id == threadID, let path = thread.path else { throw CodexVisibleHistoryError.unavailable }
        let home = profile.historyDirectory, login = profile.homeDirectory
        let worker = Task.detached(priority: .utility) {
            try NativeChatRolloutHistory.read(
                file: URL(fileURLWithPath: path),
                home: home,
                threadID: threadID,
                cursor: cursor,
                otherHomes: NativeChatRolloutHistory.accountHomes(history: home, login: login),
            )
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
