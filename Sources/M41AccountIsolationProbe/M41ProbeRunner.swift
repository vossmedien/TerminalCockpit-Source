import AccountRuntimeAdapter
import CodexAPI
import CodexAppServerAdapter
import CodexRuntime
import CoreDomain
import Foundation

struct M41ProbeRunner {
    private let fileManager = FileManager.default

    func run() async throws -> M41ProbeReport {
        let context = try makeContext()
        defer { try? fileManager.removeItem(at: context.temporaryRoot) }
        let isolation = try await probeIsolation(context)
        let invalidStatus = await probeInvalidRefresh(context)
        let version = try await M41ProbeSupport.cliVersion(executable: context.executable)
        return makeReport(
            context: context,
            isolation: isolation,
            invalidStatus: invalidStatus,
            cliVersion: version,
        )
    }
}

private extension M41ProbeRunner {
    func makeContext() throws -> M41ProbeContext {
        let repository = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
        let executable = try CodexExecutableLocator().locate(
            environment: ProcessInfo.processInfo.environment,
        ).url
        let globalHome = fileManager.homeDirectoryForCurrentUser.appending(path: ".codex")
        let profileARoot = repository.appending(path: "work/M0.3/profiles/profile-a-cli")
        let profileAHome = profileARoot.appending(path: "home")
        let profileBHome = repository.appending(path: "work/M0.3/profiles/profile-b-cli/home")
        let temporaryRoot = CodexRuntimePaths.canonicalTemporaryDirectory(fileManager: fileManager)
            .appending(path: "terminal-cockpit-m41-\(UUID())")
        try fileManager.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        return M41ProbeContext(
            executable: executable,
            globalHome: globalHome,
            profileAHome: profileAHome,
            profileBHome: profileBHome,
            temporaryRoot: temporaryRoot,
            profileA: M41ProbeSupport.runtimeProfile(
                home: profileAHome,
                sqlite: profileARoot.appending(path: "sqlite"),
                logs: profileARoot.appending(path: "logs"),
            ),
            profileB: M41ProbeSupport.runtimeProfile(
                home: profileBHome,
                logs: temporaryRoot.appending(path: "LogsB"),
            ),
        )
    }

    func probeIsolation(_ context: M41ProbeContext) async throws -> M41IsolationResult {
        let sourceA = AppServerSessionSource(
            account: CodexAccountDescriptor(id: AccountID(), name: "Probe A"),
            executableURL: context.executable,
            profile: context.profileA,
        )
        let sourceB = AppServerSessionSource(
            account: CodexAccountDescriptor(id: AccountID(), name: "Probe B"),
            executableURL: context.executable,
            profile: context.profileB,
        )
        let project = context.temporaryRoot.appending(path: "Project")
        try fileManager.createDirectory(at: project, withIntermediateDirectories: true)
        async let statusA = sourceA.status(refreshToken: true)
        async let statusB = sourceB.status(refreshToken: true)
        async let createdA = sourceA.startSession(workingDirectory: project, model: nil)
        async let createdB = sourceB.startSession(workingDirectory: project, model: nil)
        let values = try await (statusA, statusB, createdA, createdB)
        async let namedA: Void = sourceA.renameSession(threadID: values.2.threadID, name: "M4.1 Probe A")
        async let namedB: Void = sourceB.renameSession(threadID: values.3.threadID, name: "M4.1 Probe B")
        _ = try await (namedA, namedB)
        try await Task.sleep(for: .seconds(1))
        let result = await inspectIsolation(sourceA: sourceA, sourceB: sourceB, values: values)
        await sourceA.stop()
        await sourceB.stop()
        return result
    }

    func inspectIsolation(
        sourceA: AppServerSessionSource,
        sourceB: AppServerSessionSource,
        values: (CodexAccountStatus, CodexAccountStatus, CodexCreatedSession, CodexCreatedSession),
    ) async -> M41IsolationResult {
        async let listedA = try? M41ProbeSupport.allThreadIDs(sourceA)
        async let listedB = try? M41ProbeSupport.allThreadIDs(sourceB)
        async let rejectedA = M41ProbeSupport.rejectsRename(values.3.threadID, in: sourceA)
        async let rejectedB = M41ProbeSupport.rejectsRename(values.2.threadID, in: sourceB)
        async let archivedA = M41ProbeSupport.archive(values.2.threadID, in: sourceA)
        async let archivedB = M41ProbeSupport.archive(values.3.threadID, in: sourceB)
        let results = await (listedA, listedB, rejectedA, rejectedB, archivedA, archivedB)
        return M41IsolationResult(
            statusA: values.0,
            statusB: values.1,
            threadA: values.2.threadID,
            threadB: values.3.threadID,
            listedA: results.0 ?? [],
            listedB: results.1 ?? [],
            rejectedByA: results.2,
            rejectedByB: results.3,
            cleanupSucceeded: results.4 && results.5,
        )
    }
}
