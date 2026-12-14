import AccountRuntimeAdapter
import AntigravityAdapter
import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import OpenCodeAdapter
import SessionFeature
import TerminalAPI

@MainActor
enum RuntimeJournalCapture {
    struct Flight {
        let id: UUID
        let binding: RuntimeSwitchSourceBinding
        let task: Task<RuntimeJournalSnapshot, any Error>
    }

    static var inFlight: [SessionID: Flight] = [:]
    static var failures: [SessionID: String] = [:]
    /// OpenCode sources a runtime switch is capturing and stopping: maintenance starts no read there,
    /// because a read that saw the service running would boot one after the stop (F2).
    static var switching: Set<SessionID> = []
}

extension CockpitRootView {
    /// The existing maintenance cycle owns this slot; capturing never starts/resumes a conversation.
    func captureRuntimeJournals() async {
        guard isPrimaryWindow else { return }
        let sessions = workspaceSessions.filter {
            $0.threadID != nil && runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
        }
        for source in sessions where !RuntimeJournalCapture.switching.contains(source.id) {
            guard !Task.isCancelled else { return }
            do { _ = try await captureRuntimeJournal(source) }
            catch { RuntimeJournalCapture.failures[source.id] = error.localizedDescription }
        }
    }

    func captureRuntimeJournal(_ source: WorkspaceSession) async throws -> RuntimeJournalSnapshot {
        let flight: RuntimeJournalCapture.Flight
        if let existing = RuntimeJournalCapture.inFlight[source.id] {
            guard existing.binding == RuntimeSwitchSourceBinding(source) else {
                throw RuntimeJournalError.bindingChanged
            }
            flight = existing
        } else {
            flight = .init(id: UUID(), binding: .init(source), task: Task { @MainActor in
                try await captureRuntimeJournalSource(source)
            })
            RuntimeJournalCapture.inFlight[source.id] = flight
        }
        defer {
            if RuntimeJournalCapture.inFlight[source.id]?.id == flight.id {
                RuntimeJournalCapture.inFlight[source.id] = nil
            }
        }
        return try await flight.task.value
    }

    /// A capture that proves it read the source now: it waits for a maintenance flight instead of
    /// reusing its possibly older export, and an OpenCode source whose own service does not answer
    /// fails instead of keeping the stored state. A runtime switch takes it before stopping the source.
    func captureFreshRuntimeJournal(_ source: WorkspaceSession) async throws -> RuntimeJournalSnapshot {
        if let running = RuntimeJournalCapture.inFlight[source.id] {
            _ = try? await running.task.value
        }
        return try await captureRuntimeJournalSource(source, requiresRead: true)
    }

    private func captureRuntimeJournalSource(
        _ source: WorkspaceSession, requiresRead: Bool = false,
    ) async throws -> RuntimeJournalSnapshot {
        guard let thread = source.threadID else { throw RuntimeJournalError.unavailable }
        let store = RuntimeSessionJournalStore.shared
        let snapshot = try await store.snapshot(for: source.id)
        let target = runtimeSwitchRequest(for: source).runtimeTarget
        let segment = snapshot.segments.last.flatMap {
            $0.target == target && $0.threadID == thread && $0.historyAccountID == source.effectiveHistoryAccountID
                && $0.workingDirectory == source.path ? $0 : nil
        } ?? RuntimeSessionSegment(
            sessionID: source.id, target: target, historyAccountID: source.effectiveHistoryAccountID,
            threadID: thread, workingDirectory: source.path,
        )
        let observation: RuntimeJournalObservation? = if source.isClaudeSession {
            try await claudeJournalObservation(source, segment: segment, snapshot: snapshot)
        } else if source.isOpenCodeSession {
            try await openCodeJournalObservation(source, segment: segment)
        } else if source.isAntigravitySession {
            try await antigravityJournalObservation(source, segment: segment)
        } else {
            try await codexJournalObservation(source, segment: segment, snapshot: snapshot)
        }
        guard workspaceSessions.contains(where: {
            RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(source)
        }) else { throw RuntimeJournalError.bindingChanged }
        try Task.checkCancellation()
        // An OpenCode tile whose own service does not run is not read (F2): the stored state stays.
        guard let observation else {
            guard !requiresRead else { throw RuntimeJournalError.unavailable }
            return snapshot
        }
        if observation.entries.isEmpty, snapshot.cursor(for: segment) == observation.cursor {
            return snapshot
        }
        let captured = try await store.append(observation)
        RuntimeJournalCapture.failures[source.id] = nil
        return captured
    }

    private func claudeJournalObservation(
        _ source: WorkspaceSession, segment: RuntimeSessionSegment, snapshot: RuntimeJournalSnapshot,
    ) async throws -> RuntimeJournalObservation {
        guard let conversation = UUID(uuidString: segment.threadID) else { throw RuntimeJournalError.unavailable }
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: source.accountID)
        let directory = URL(fileURLWithPath: source.path)
        var cursor = snapshot.cursor(for: segment)?.next
        var pages: [ClaudeJournalPage] = []
        repeat {
            try Task.checkCancellation()
            let captured = cursor
            let page = try await Task.detached(priority: .utility) {
                try ClaudeJournalPage.read(
                    sessionID: conversation, workingDirectory: directory,
                    configurationDirectory: configuration, cursor: captured,
                )
            }.value
            guard !page.hasMore || page.cursor != cursor else { throw RuntimeJournalError.invalidLog }
            cursor = page.cursor
            pages.append(page)
            if !page.hasMore {
                break
            }
        } while true
        guard let last = pages.last else {
            throw RuntimeJournalError.unavailable
        }
        let capturedPages = pages
        let entries = try await Task.detached(priority: .utility) {
            try Self.claudeJournalEntries(capturedPages)
        }.value
        return .init(
            segment: segment, entries: entries,
            cursor: .init(
                revision: last.revision,
                next: last.cursor,
                complete: last.complete,
                gap: last.complete ? nil : "Unvollständige native Endzeile; erneut lesen.",
            ),
        )
    }

    private nonisolated static func claudeJournalEntries(_ pages: [ClaudeJournalPage]) throws -> [RuntimeJournalEntry] {
        try pages.flatMap(\.messages).map { message -> RuntimeJournalEntry in
            guard let id = message.recordID, !id.isEmpty else { throw RuntimeJournalError.missingNativeIdentity }
            return .init(
                nativeID: id, kind: message.role == .user ? .user : .assistant, text: message.text,
                nativeDate: message.date, endsTurn: message.endsTurn,
            )
        }
    }

    private func codexJournalObservation(
        _ source: WorkspaceSession, segment: RuntimeSessionSegment, snapshot: RuntimeJournalSnapshot,
    ) async throws -> RuntimeJournalObservation {
        guard let commands = sessionCommands else { throw RuntimeJournalError.unavailable }
        let backfilled = snapshot.cursor(for: segment)?.complete == true
        var cursor: CodexVisibleHistoryCursor?
        var cursors = Set<CodexVisibleHistoryCursor>()
        var pages: [[RuntimeJournalEntry]] = []
        repeat {
            try Task.checkCancellation()
            let page = try await commands.readVisibleHistoryPage(
                accountID: source.accountID, threadID: segment.threadID, cursor: cursor,
            )
            let entries = try page.entries.map { item -> RuntimeJournalEntry in
                guard let id = item.message.id, !id.isEmpty else { throw RuntimeJournalError.missingNativeIdentity }
                return .init(
                    nativeID: id,
                    kind: item.message.role == .user ? .user : .assistant,
                    text: item.message.text,
                    nativeDate: item.recordedAt,
                )
            }
            pages.append(entries)
            // Process the complete newest page before stopping: a streaming item may have changed.
            if backfilled, entries.contains(where: { snapshot.contains(nativeID: $0.nativeID, in: segment) }) {
                break
            }
            cursor = page.nextCursor
            if let cursor, !cursors.insert(cursor).inserted {
                throw CodexVisibleHistoryError.invalidPagination
            }
        } while cursor != nil
        let entries = pages.reversed().flatMap(\.self)
        let revision = entries.last?.nativeID ?? snapshot.cursor(for: segment)?.revision ?? "empty"
        return .init(segment: segment, entries: entries, cursor: .init(revision: revision, complete: true))
    }

    /// The tile's own configuration, locally or on another Mac, reaches the tile's own running service.
    /// The account environment found none and started one per read, whose boot restarted every live
    /// tile's turn on the shared database (F2, 17.11.2026). Nil when that service does not run.
    private func openCodeJournalObservation(
        _ source: WorkspaceSession, segment: RuntimeSessionSegment,
    ) async throws -> RuntimeJournalObservation? {
        let lookup = try await openCodeTileLookup(source)
        guard let data = await openCodeJournalExport(threadID: segment.threadID, lookup: lookup) else {
            return nil
        }
        return try await Task.detached(priority: .utility) {
            try RuntimeJournalOpenCodeExport.observation(data, segment: segment)
        }.value
    }

    private func antigravityJournalObservation(
        _ source: WorkspaceSession, segment: RuntimeSessionSegment,
    ) async throws -> RuntimeJournalObservation {
        let home = AntigravityAccountsController.shared.isolatedHome(for: source.accountID)
        let threadID = segment.threadID
        let messages = try await Task.detached(priority: .utility) {
            try AntigravityTranscriptReader.read(conversationID: threadID, home: home) ?? []
        }.value
        let entries = messages.map { message in
            RuntimeJournalEntry(
                nativeID: "step-\(message.stepIndex)",
                kind: message.role == .user ? .user : .assistant,
                text: message.text,
                nativeDate: message.date,
                endsTurn: message.endsTurn,
            )
        }
        let revision = entries.last?.nativeID ?? "empty"
        return .init(segment: segment, entries: entries, cursor: .init(revision: revision, complete: true))
    }

    /// Nil while the tile's own service does not run: the read would start one, so the journal keeps its
    /// last state and reads again on the next pass.
    func openCodeJournalExport(threadID: String, lookup: TerminalLaunchConfiguration) async -> Data? {
        await readOpenCodeStore(lookup) { lookup in
            OpenCodeSessionLookup.export(
                executable: lookup.executable, environment: lookup.environment,
                directory: lookup.workingDirectory, sessionID: threadID,
            )
        }
    }
}
