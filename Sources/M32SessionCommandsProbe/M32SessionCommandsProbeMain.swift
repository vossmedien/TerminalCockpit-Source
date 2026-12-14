import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import Foundation

@main
enum M32SessionCommandsProbeMain {
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("M3.2 probe FAIL: \(error.localizedDescription)\n".utf8))
            Foundation.exit(1)
        }
    }
}

private extension M32SessionCommandsProbeMain {
    static func run() async throws {
        let workspace = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let profile = makeProfile(workspace: workspace)
        let executable = try CodexExecutableLocator().locate(
            environment: ProcessInfo.processInfo.environment,
        ).url
        let client = try await CodexAppServerClient.connect(
            executableURL: executable,
            profile: profile,
            clientInfo: AppServerClientInfo(
                name: "terminal_cockpit_m32_probe",
                title: "Terminal Cockpit M3.2 Probe",
                version: "0.3.2",
            ),
        )
        let startedAt = DispatchTime.now().uptimeNanoseconds
        do {
            let result = try await exercise(client: client, workspace: workspace)
            await client.stop()
            let evidence = try await verifyAfterRestart(
                executableURL: executable,
                profile: profile,
                result: result,
                duration: milliseconds(since: startedAt),
            )
            try write(evidence, workspace: workspace)
            guard evidence.passed else { throw ProbeError.acceptanceFailed }
            print("M3.2 probe PASS: start, resume, interrupt, fork, rename and archive verified")
        } catch {
            await client.stop()
            throw error
        }
    }

    static func exercise(
        client: CodexAppServerClient,
        workspace: URL,
    ) async throws -> CommandResult {
        var identifiers: [String] = []
        do {
            let suffix = ISO8601DateFormatter().string(from: Date())
            let started = try await client.startThread(cwd: workspace, timeout: .seconds(90))
            let originalID = started.thread.id
            identifiers.append(originalID)
            try await client.setThreadName(
                threadID: originalID,
                name: "M3.2 Runtime \(suffix)",
                timeout: .seconds(90),
            )
            let resumed = try await client.resumeThread(id: originalID, cwd: workspace, timeout: .seconds(90))
            let turns = try await interruptAndMaterialize(client: client, threadID: originalID)
            let originalRead = try await client.readThread(id: originalID)
            let fork = try await forkRenameAndArchive(
                client: client,
                originalID: originalID,
                workspace: workspace,
                model: started.model,
                suffix: suffix,
            )
            let forkID = fork.id
            identifiers.insert(forkID, at: 0)
            return CommandResult(
                originalID: originalID,
                forkID: forkID,
                originalRenamed: originalRead.thread.name?.hasPrefix("M3.2 Runtime ") == true,
                resumed: resumed.thread.id == originalID,
                turnAccepted: turns.accepted,
                turnInterrupted: turns.interrupted,
                postInterruptTurnCompleted: turns.materialized,
                forkRenamed: fork.renamed,
            )
        } catch {
            await cleanup(client: client, identifiers: identifiers)
            throw error
        }
    }

    static func interruptAndMaterialize(
        client: CodexAppServerClient,
        threadID: String,
    ) async throws -> TurnChecks {
        let turn = try await client.startTurn(
            threadID: threadID,
            text: "Run the shell command sleep 20, then reply exactly M32_DONE.",
        )
        try? await Task.sleep(for: .milliseconds(250))
        let interrupted = try await client.interruptActiveTurn(threadID: threadID)
        let completed = await client.waitForNotification(
            method: "turn/completed",
            containing: turn.turn.id,
            timeout: .seconds(15),
        )
        let materialization = try await client.startTurn(
            threadID: threadID,
            text: "Reply exactly M32_READY. Do not call tools.",
        )
        let materialized = await client.waitForNotification(
            method: "turn/completed",
            containing: materialization.turn.id,
            timeout: .seconds(15),
        )
        return TurnChecks(
            accepted: !turn.turn.id.isEmpty,
            interrupted: interrupted && completed,
            materialized: materialized,
        )
    }

    static func forkRenameAndArchive(
        client: CodexAppServerClient,
        originalID: String,
        workspace: URL,
        model: String,
        suffix: String,
    ) async throws -> (id: String, renamed: Bool) {
        let forked = try await client.forkThread(
            id: originalID,
            cwd: workspace,
            model: model,
            timeout: .seconds(90),
        )
        do {
            try await client.setThreadName(
                threadID: forked.thread.id,
                name: "M3.2 Runtime Fork \(suffix)",
                timeout: .seconds(90),
            )
            let read = try await client.readThread(id: forked.thread.id)
            try await client.archiveThread(id: forked.thread.id, timeout: .seconds(90))
            try await client.archiveThread(id: originalID, timeout: .seconds(90))
            try? await Task.sleep(for: .milliseconds(250))
            return (forked.thread.id, read.thread.name?.hasPrefix("M3.2 Runtime Fork ") == true)
        } catch {
            await cleanup(client: client, identifiers: [forked.thread.id, originalID])
            throw error
        }
    }

    static func verify(
        client: CodexAppServerClient,
        result: CommandResult,
        duration: Double,
    ) async throws -> M32ProbeEvidence {
        let active = try await allThreads(client: client, archived: false)
        let archived = try await allThreads(client: client, archived: true)
        let activeIDs = Set(active.map(\.id))
        let archivedIDs = Set(archived.map(\.id))
        let activeClean = !activeIDs.contains(result.originalID) && !activeIDs.contains(result.forkID)
        let archivedBoth = archivedIDs.contains(result.originalID) && archivedIDs.contains(result.forkID)
        return M32ProbeEvidence(
            generatedAt: Date(),
            profile: "isolated-profile-b",
            threadStarted: !result.originalID.isEmpty,
            threadRenamed: result.originalRenamed,
            threadResumed: result.resumed,
            activeTurnAccepted: result.turnAccepted,
            activeTurnInterrupted: result.turnInterrupted,
            postInterruptTurnCompleted: result.postInterruptTurnCompleted,
            threadForked: result.forkID != result.originalID,
            forkRenamed: result.forkRenamed,
            originalArchived: archivedIDs.contains(result.originalID),
            forkArchived: archivedIDs.contains(result.forkID),
            activeListCleaned: activeClean,
            archivedListContainsBoth: archivedBoth,
            commandDurationMilliseconds: duration,
            persistedIdentifiers: false,
            passed: result.originalRenamed && result.resumed && result.turnInterrupted
                && result.postInterruptTurnCompleted
                && result.forkRenamed && activeClean && archivedBoth,
        )
    }

    static func verifyAfterRestart(
        executableURL: URL,
        profile: CodexRuntimeProfile,
        result: CommandResult,
        duration: Double,
    ) async throws -> M32ProbeEvidence {
        let client = try await CodexAppServerClient.connect(
            executableURL: executableURL,
            profile: profile,
            clientInfo: AppServerClientInfo(
                name: "terminal_cockpit_m32_verify",
                title: "Terminal Cockpit M3.2 Verification",
                version: "0.3.2",
            ),
        )
        do {
            let evidence = try await verify(client: client, result: result, duration: duration)
            await client.stop()
            return evidence
        } catch {
            await client.stop()
            throw error
        }
    }
}
