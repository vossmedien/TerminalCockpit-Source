import CockpitInboxFeature
import CompanionAPI
import CoreDomain
import Foundation

extension CockpitRootView {
    func addingCompanionFileLinks(
        to snapshot: CompanionSessionSnapshot, session: WorkspaceSession,
    ) -> CompanionSessionSnapshot {
        var result = snapshot
        var links = companionFileReferences(for: snapshot, session: session)
        while !links.isEmpty {
            result.fileLinks = links
            if CockpitCompanionEnvelopeFit.fits(result) {
                return result
            }
            links.removeLast()
        }
        return snapshot
    }

    func executeCompanionHistoryCommand(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        if command.action == .readSessionFile {
            return await readFileFromCompanion(command, execution: execution)
        }
        return executeCompanionSummary(command, execution: execution)
    }

    func companionFileReferences(
        for snapshot: CompanionSessionSnapshot, session: WorkspaceSession,
    ) -> [CompanionFileReference] {
        guard CockpitCompanion.shared.level >= .readOnly, !CockpitCompanion.shared.isPairing else { return [] }
        // Nothing to link and nothing to retract: no path resolution for the many sessions without
        // mirrored text (sample of build 1616: the source lookup ~11 % of the main thread).
        if snapshot.messages.isEmpty, snapshot.summary?.text == nil,
           !CockpitCompanionFileReferences.hasPublished(sessionID: session.id.rawValue) {
            return []
        }
        guard let source = companionFileSource(session),
              snapshot.sourceAccountID == source.accountID, snapshot.sourceThreadID == source.threadID else {
            return []
        }
        var report: CockpitCompanionFileLinkMemo.Report?
        if let summary = snapshot.summary, summary.status == .completed,
           summary.sourceAccountID == source.accountID, summary.sourceThreadID == source.threadID,
           let text = summary.text {
            report = .init(id: "report:" + summary.requestID.uuidString, text: text)
        }
        return CockpitCompanionFileLinkMemo.references(source: source, messages: snapshot.messages, report: report) {
            CockpitCompanionFileReferences.publish(
                source: source, messages: $0, authorize: CockpitCompanion.shared.accessValidator(),
            )
        }
    }

    /// Memoised per session for 30 s or until the projects change: the owner lookup compared all
    /// project roots for every session in every iPhone snapshot (1709: ~4 % of the main thread).
    private func companionFileSource(_ session: WorkspaceSession) -> CompanionFileSource? {
        CockpitCompanionFileSourceMemo.source(
            session, projectsRevision: projectController.projectsRevision,
        ) { resolvedCompanionFileSource(session) }
    }

    private func resolvedCompanionFileSource(_ session: WorkspaceSession) -> CompanionFileSource? {
        let projects = projectController.listedProjects
        guard let thread = session.threadID,
              let project = projects.first(where: { $0.id == session.projectID }),
              CockpitWorktrees.project(containing: URL(fileURLWithPath: session.path), projects: projects)?
              .id == project.id else { return nil }
        return CompanionFileSource(
            projectID: project.id.rawValue, projectPath: project.canonicalPath, sessionPath: session.path,
            sessionID: session.id.rawValue, accountID: session.accountID.rawValue,
            historyAccountID: session.effectiveHistoryAccountID.rawValue, threadID: thread,
        )
    }

    private func requireCompanionFileReference(_ reference: CompanionFileReference) throws {
        try CockpitCompanionFileReferences.require(reference)
        guard let session = workspaceSessions.first(where: { $0.id.rawValue == reference.source.sessionID }),
              companionFileSource(session) == reference.source else { throw CompanionFileFailure.changed }
        let messages = companionMessages(session, orchestration?.liveSnapshots[session.id])
        let reply = messages
            .first { "reply:" + CompanionFileReference.messageKey($0.stableKey) == reference.messageID }?.text
        let summary = summaries.result(for: session)
        let report = summary.flatMap { report -> String? in
            guard report.status == .completed, "report:" + report.requestID.uuidString == reference.messageID,
                  report.sourceAccountID == reference.source.accountID,
                  report.sourceThreadID == reference.source.threadID else { return nil }
            return report.text
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let text = reply ?? report, let markdown = try? AttributedString(markdown: text, options: options),
              markdown.runs.contains(where: { $0.link?.absoluteString == reference.link }) else {
            throw CompanionFileFailure.unavailable
        }
    }

    func readFileFromCompanion(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard let reference = command.fileRequest else { return .malformed }
        let authorize: @MainActor @Sendable () async throws -> Void = {
            try await execution.requireForEffect()
            try requireCompanionFileReference(reference)
        }
        do {
            try await authorize()
            let file = try await Task.detached(priority: .userInitiated) {
                try CockpitCompanionFileReader.read(reference)
            }.value
            try await authorize()
            let authentication = execution.permit.authentication
            let reply = CompanionFileReply(
                requestID: command.commandID, reference: reference, pairID: authentication.pairID,
                epoch: authentication.epoch, recipientID: authentication.senderID,
                name: file.name, data: file.data, expiresAt: Date().addingTimeInterval(60),
            )
            try CockpitCompanion.shared.bridge.recordFileReply(reply, for: command, authorize: authorize)
            return nil
        } catch {
            explain(
                command.commandID,
                (error as? CompanionFileFailure)?.localizedDescription
                    ?? CompanionFileFailure.denied.localizedDescription,
            )
            return .failed
        }
    }
}

/// The size check encodes a whole session; an equal snapshot that fitted last tick fits again.
@MainActor
enum CockpitCompanionEnvelopeFit {
    /// Same bound as the bridge's payload cache; above it the cache restarts instead of growing.
    static let maximumEntries = 256
    private static var fitting: [UUID: CompanionSessionSnapshot] = [:]

    static func fits(_ snapshot: CompanionSessionSnapshot) -> Bool {
        if fitting[snapshot.sessionID] == snapshot {
            return true
        }
        guard let envelope = try? CompanionEnvelope.encode(snapshot) else { return false }
        // Equality is canonical, size is in bytes: another normalization of equal text can grow it
        // (at most threefold in UTF-8). Only a snapshot well inside the limit is remembered.
        guard envelope.payload.count <= CompanionEnvelope.maximumPayloadBytes / 4 else {
            fitting[snapshot.sessionID] = nil
            return true
        }
        if fitting.count >= maximumEntries {
            fitting.removeAll()
        }
        fitting[snapshot.sessionID] = snapshot
        return true
    }
}

@MainActor
enum CockpitCompanionFileSourceMemo {
    private struct Key: Equatable {
        let path: String
        let projectID: ProjectID
        let threadID: String?
        let accountID: AccountID
        let historyAccountID: AccountID
        let projectsRevision: Int
    }

    /// Worktree registrations are read with the same lifetime by `CockpitWorktreeResolution`.
    static let lifetime: TimeInterval = 30
    private static var entries: [SessionID: (key: Key, source: CompanionFileSource?, at: Date)] = [:]

    static func source(
        _ session: WorkspaceSession, projectsRevision: Int, now: Date = Date(),
        resolve: () -> CompanionFileSource?,
    ) -> CompanionFileSource? {
        let key = Key(
            path: session.path, projectID: session.projectID, threadID: session.threadID,
            accountID: session.accountID, historyAccountID: session.effectiveHistoryAccountID,
            projectsRevision: projectsRevision,
        )
        if let entry = entries[session.id], entry.key == key, now.timeIntervalSince(entry.at) < lifetime {
            return entry.source
        }
        let source = resolve()
        if entries.count > 2000 {
            entries.removeAll()
        }
        entries[session.id] = (key, source, now)
        return source
    }
}
