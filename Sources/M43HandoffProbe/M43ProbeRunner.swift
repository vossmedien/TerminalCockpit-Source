import CodexAPI
@_spi(M43Probe) import CodexAppServerAdapter
import CodexLaunchAdapter
import CodexRuntime
import CoreDomain
import Foundation
import SessionFeature

struct M43ProbeRunner {
    let sourceAccount = CodexAccountDescriptor(
        id: AccountID(rawValue: probeUUID("AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")),
        name: "Account A",
    )
    let targetAccount = CodexAccountDescriptor(
        id: AccountID(rawValue: probeUUID("BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")),
        name: "Account B",
    )

    func run(_ options: M43ProbeOptions) async throws -> M43ProbeReport {
        let source = try makeSource(for: options.sourceHome, account: sourceAccount, codex: options.codex)
        let target = try makeSource(for: options.targetHome, account: targetAccount, codex: options.codex)
        var targetThreadID: String?
        do {
            let identities = await (source.status(refreshToken: false), target.status(refreshToken: false))
            let usage = try await source.readUsage()
            let before = try await selectSource(in: source)
            let outcome = try await coordinator(source: source, target: target).handoff(
                reference(before),
                to: targetAccount.id,
                turnPolicy: .waitForCompletion,
            )
            guard let materializedThreadID = outcome.launch.threadID else {
                throw M43ProbeError.targetThreadDidNotMaterialize
            }
            targetThreadID = materializedThreadID
            try await target.materializeInjectedItems(
                threadID: materializedThreadID,
                verificationText: "Reply exactly M43_TARGET_READY. Do not call tools.",
            )
            let report = try await report(
                identities: identities,
                usage: usage,
                before: before,
                outcome: outcome,
                source: source,
                target: target,
            )
            let targetCleaned = await cleanup(targetThreadID, in: target)
            await source.stop()
            await target.stop()
            return report.withCleanup(targetCleaned)
        } catch {
            _ = await cleanup(targetThreadID, in: target)
            await source.stop()
            await target.stop()
            throw error
        }
    }
}

private func probeUUID(_ value: String) -> UUID {
    guard let uuid = UUID(uuidString: value) else {
        preconditionFailure("Invalid M4.3 probe UUID")
    }
    return uuid
}

extension M43ProbeRunner {
    func makeSource(
        for home: URL,
        account: CodexAccountDescriptor,
        codex: URL,
    ) throws -> AppServerSessionSource {
        let profile = runtimeProfile(home)
        try profile.prepare()
        return AppServerSessionSource(account: account, executableURL: codex, profile: profile)
    }

    func runtimeProfile(_ home: URL) -> CodexRuntimeProfile {
        CodexRuntimeProfile(
            homeDirectory: home,
            sqliteDirectory: home,
            logDirectory: home.appending(path: "logs"),
        )
    }

    func reference(_ fixture: M43SourceFixture) -> ProjectSessionReference {
        ProjectSessionReference(
            threadID: fixture.record.threadID,
            account: sourceAccount,
            title: fixture.record.name ?? "Bestehende Quellsession",
            lastTask: fixture.record.preview,
            status: fixture.record.status,
            model: nil,
            modelProvider: fixture.record.modelProvider,
            branch: fixture.record.branch,
            workingDirectory: fixture.record.workingDirectory,
            updatedAt: fixture.record.updatedAt,
            archived: fixture.record.archived,
            reachability: .available,
        )
    }

    func selectSource(in source: AppServerSessionSource) async throws -> M43SourceFixture {
        for archived in [false, true] {
            let page = try await source.listSessions(cursor: nil, archived: archived, limit: 100)
            for record in page.sessions {
                let context = try await source.readHandoffContext(
                    threadID: record.threadID,
                    limits: CodexHandoffLimits(),
                )
                if !context.visibleHistory.isEmpty {
                    return M43SourceFixture(record: record, context: context)
                }
            }
        }
        throw M43ProbeError.sourceHistoryMissing
    }

    func coordinator(
        source: AppServerSessionSource,
        target: AppServerSessionSource,
    ) -> SessionCommandCoordinator {
        SessionCommandCoordinator(
            commanders: [source, target],
            launchPlanner: CodexLaunchPlanner(),
        )
    }

    func cleanup(_ threadID: String?, in source: AppServerSessionSource) async -> Bool {
        guard let threadID else { return true }
        do {
            try await source.archiveSession(threadID: threadID)
            return true
        } catch {
            return false
        }
    }
}

struct M43SourceFixture {
    let record: CodexSessionRecord
    let context: CodexHandoffContext
}

private enum M43ProbeError: Error {
    case sourceHistoryMissing
    case targetThreadDidNotMaterialize
}
