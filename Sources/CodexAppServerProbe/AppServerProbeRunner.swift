import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import Foundation

enum AppServerProbeRunner {
    static func run(options: ProbeOptions) async throws -> AppServerProbeReport {
        let prepared = try await prepareRun(options: options)
        let first = try await firstPass(
            options: options,
            executableIdentity: prepared.executableIdentity,
            profileA: prepared.profileA,
            profileB: prepared.profileB,
        )
        try revalidateRun(prepared, options: options)
        let resumed = try await resumePass(
            options: options,
            executableIdentity: prepared.executableIdentity,
            profileA: prepared.profileA,
            profileB: prepared.profileB,
            first: first,
        )
        try revalidateRun(prepared, options: options)

        return makeReport(
            capabilities: prepared.capabilities,
            profileSecurity: prepared.profileSecurity,
            profiles: first,
            resumed: resumed,
        )
    }
}

extension AppServerProbeRunner {
    struct FirstPass: Sendable {
        let source: ProfileProbeState
        let target: ProfileProbeState
        let accountAfterTarget: AccountSignature
        let sourceSeesTarget: Bool
        let targetSeesSource: Bool
        let markerReadBeforeRestart: Bool
    }

    struct ResumePass: Sendable {
        let sourceResumed: Bool
        let targetResumed: Bool
        let sourceAccount: AccountSignature
        let targetAccount: AccountSignature
        let markerPresent: Bool
        let sourceListed: Bool
        let targetListed: Bool
        let sourceSeesTarget: Bool
        let targetSeesSource: Bool
    }
}

private extension AppServerProbeRunner {
    static func firstPass(
        options: ProbeOptions,
        executableIdentity: CodexExecutableIdentity,
        profileA: CodexRuntimeProfile,
        profileB: CodexRuntimeProfile,
    ) async throws -> FirstPass {
        let clients = try await ProbeClientPair.connect(
            executable: options.codexURL,
            executableIdentity: executableIdentity,
            sourceProfile: profileA,
            targetProfile: profileB,
        )
        do {
            let result = try await performFirstPass(
                options: options,
                profileA: profileA,
                profileB: profileB,
                clients: clients,
            )
            guard await clients.stop() else { throw ProbeClientPair.processReapingError }
            return result
        } catch {
            guard await clients.stop() else { throw ProbeClientPair.processReapingError }
            throw error
        }
    }

    static func performFirstPass(
        options: ProbeOptions,
        profileA: CodexRuntimeProfile,
        profileB: CodexRuntimeProfile,
        clients: ProbeClientPair,
    ) async throws -> FirstPass {
        let source = try await ProfileProbe.start(
            label: "profile-a",
            client: clients.source,
            profile: profileA,
            cwd: options.workingDirectory,
            materializationItem: HandoffItem.sourceValue,
        )
        let target = try await ProfileProbe.start(
            label: "profile-b",
            client: clients.target,
            profile: profileB,
            cwd: options.workingDirectory,
            materializationItem: HandoffItem.value,
        )

        let sourceThreadIDs = try await ProbeThreadCatalog.threadIDs(
            client: clients.source,
            cwd: options.workingDirectory,
        )
        let targetThreadIDs = try await ProbeThreadCatalog.threadIDs(
            client: clients.target,
            cwd: options.workingDirectory,
        )
        let targetRead = try await clients.target.readThread(id: target.threadID, includeTurns: true)
        let accountAfter = try await ProfileProbe.accountSignature(client: clients.source)

        return FirstPass(
            source: source,
            target: target,
            accountAfterTarget: accountAfter,
            sourceSeesTarget: sourceThreadIDs.contains(target.threadID),
            targetSeesSource: targetThreadIDs.contains(source.threadID),
            markerReadBeforeRestart: targetRead.thread.turns.contains { $0.contains(string: HandoffItem.marker) },
        )
    }

    static func resumePass(
        options: ProbeOptions,
        executableIdentity: CodexExecutableIdentity,
        profileA: CodexRuntimeProfile,
        profileB: CodexRuntimeProfile,
        first: FirstPass,
    ) async throws -> ResumePass {
        let clients = try await ProbeClientPair.connect(
            executable: options.codexURL,
            executableIdentity: executableIdentity,
            sourceProfile: profileA,
            targetProfile: profileB,
        )
        do {
            let result = try await performResumePass(options: options, first: first, clients: clients)
            guard await clients.stop() else { throw ProbeClientPair.processReapingError }
            return result
        } catch {
            guard await clients.stop() else { throw ProbeClientPair.processReapingError }
            throw error
        }
    }

    static func performResumePass(
        options: ProbeOptions,
        first: FirstPass,
        clients: ProbeClientPair,
    ) async throws -> ResumePass {
        let source = try await clients.source.resumeThread(
            id: first.source.threadID,
            cwd: options.workingDirectory,
            timeout: .seconds(90),
        )
        let target = try await clients.target.resumeThread(
            id: first.target.threadID,
            cwd: options.workingDirectory,
            timeout: .seconds(90),
        )
        let marker = target.thread.turns.contains { $0.contains(string: HandoffItem.marker) }
        let sourceThreadIDs = try await ProbeThreadCatalog.threadIDs(
            client: clients.source,
            cwd: options.workingDirectory,
        )
        let targetThreadIDs = try await ProbeThreadCatalog.threadIDs(
            client: clients.target,
            cwd: options.workingDirectory,
        )
        let sourceAccount = try await ProfileProbe.accountSignature(client: clients.source)
        let targetAccount = try await ProfileProbe.accountSignature(client: clients.target)
        return ResumePass(
            sourceResumed: source.thread.id == first.source.threadID,
            targetResumed: target.thread.id == first.target.threadID,
            sourceAccount: sourceAccount,
            targetAccount: targetAccount,
            markerPresent: marker,
            sourceListed: sourceThreadIDs.contains(first.source.threadID),
            targetListed: targetThreadIDs.contains(first.target.threadID),
            sourceSeesTarget: sourceThreadIDs.contains(first.target.threadID),
            targetSeesSource: targetThreadIDs.contains(first.source.threadID),
        )
    }
}
