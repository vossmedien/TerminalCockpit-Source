import CodexAPI
@_spi(M43Probe) import CodexAppServerAdapter
import Foundation
import SessionFeature

extension M43ProbeRunner {
    func report(
        identities: (CodexAccountStatus, CodexAccountStatus),
        usage: CodexUsageSnapshot,
        before: M43SourceFixture,
        outcome: SessionHandoffOutcome,
        source: AppServerSessionSource,
        target: AppServerSessionSource,
    ) async throws -> M43ProbeReport {
        let sourcePage = try await source.listSessions(
            cursor: nil,
            archived: before.record.archived,
            limit: 100,
        )
        let targetPage = try await target.listSessions(cursor: nil, archived: false, limit: 100)
        let after = try await source.readHandoffContext(
            threadID: before.record.threadID,
            limits: CodexHandoffLimits(),
        )
        let afterRecord = sourcePage.sessions.first { $0.threadID == before.record.threadID }
        return M43ProbeReport(
            capturedAt: Date(),
            distinctAuthenticatedAccounts: distinct(identities.0, identities.1),
            sourceAtUsageLimit: (usage.primary?.usedPercent ?? 0) >= 100,
            distinctThreadIDs: outcome.origin.threadID != outcome.launch.threadID,
            sourceStillPresent: afterRecord != nil && !after.visibleHistory.isEmpty,
            sourceMetadataUnchanged: after == before.context && metadataMatches(before.record, afterRecord),
            sourceHiddenFromTarget: !targetPage.sessions.contains { $0.threadID == outcome.origin.threadID },
            targetHiddenFromSource: !sourcePage.sessions.contains { $0.threadID == outcome.launch.threadID },
            targetUsesRequestedAccount: outcome.launch.account == targetAccount,
            targetUsesSourceDirectory: outcome.launch.workingDirectory.path == before.record.workingDirectory,
            boundedVisibleContextTransferred: outcome.transferredMessageCount > 0
                && outcome.transferredMessageCount <= CodexHandoffLimits().maximumMessages,
            targetIdentifiesNewThread: outcome.origin.threadID != outcome.launch.threadID
                && outcome.launch.title.contains("Übergabe"),
            targetAcceptedVerificationTurn: true,
            cleanupSucceeded: false,
        )
    }

    private func distinct(_ first: CodexAccountStatus, _ second: CodexAccountStatus) -> Bool {
        guard case let .signedIn(firstIdentity) = first,
              case let .signedIn(secondIdentity) = second,
              let firstEmail = firstIdentity.email,
              let secondEmail = secondIdentity.email
        else { return false }
        return firstEmail.caseInsensitiveCompare(secondEmail) != .orderedSame
    }

    private func metadataMatches(_ before: CodexSessionRecord, _ after: CodexSessionRecord?) -> Bool {
        before.threadID == after?.threadID
            && before.name == after?.name
            && before.workingDirectory == after?.workingDirectory
            && before.archived == after?.archived
    }
}

extension M43ProbeReport {
    func withCleanup(_ cleanupSucceeded: Bool) -> Self {
        Self(
            capturedAt: capturedAt,
            distinctAuthenticatedAccounts: distinctAuthenticatedAccounts,
            sourceAtUsageLimit: sourceAtUsageLimit,
            distinctThreadIDs: distinctThreadIDs,
            sourceStillPresent: sourceStillPresent,
            sourceMetadataUnchanged: sourceMetadataUnchanged,
            sourceHiddenFromTarget: sourceHiddenFromTarget,
            targetHiddenFromSource: targetHiddenFromSource,
            targetUsesRequestedAccount: targetUsesRequestedAccount,
            targetUsesSourceDirectory: targetUsesSourceDirectory,
            boundedVisibleContextTransferred: boundedVisibleContextTransferred,
            targetIdentifiesNewThread: targetIdentifiesNewThread,
            targetAcceptedVerificationTurn: targetAcceptedVerificationTurn,
            cleanupSucceeded: cleanupSucceeded,
        )
    }
}
