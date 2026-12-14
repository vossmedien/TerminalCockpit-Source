import Foundation
import TerminalAPI

@MainActor
extension SpikeE2ECoordinator {
    func typeText(_ text: String, keyInterval: Duration = .milliseconds(20)) async throws {
        for character in text {
            try session.send(Data(String(character).utf8))
            try await Task.sleep(for: keyInterval)
        }
    }

    func perform<Value>(
        _ stage: SpikeE2EStage,
        operation: () async throws -> Value,
    ) async throws -> Value {
        let startedAt = Date()
        do {
            let value = try await operation()
            try state.record(
                stage,
                outcome: .passed,
                elapsedMilliseconds: Self.elapsedMilliseconds(since: startedAt),
            )
            return value
        } catch {
            try? state.record(
                stage,
                outcome: .failed,
                elapsedMilliseconds: Self.elapsedMilliseconds(since: startedAt),
            )
            throw error
        }
    }

    func startCodex(additionalArguments: [String]) async throws -> SessionStart {
        let cursor = events.count
        guard let trustedExecutableIdentity else {
            throw SpikeE2EFailureCode.codexLaunchFailed
        }
        let launchConfiguration = TerminalLaunchConfiguration(
            executable: configuration.codexExecutable,
            arguments: configuration.runtimeProfile.arguments + additionalArguments,
            workingDirectory: configuration.workingDirectory,
            environment: configuration.runtimeProfile.environment,
        )
        do {
            let preparedConfiguration = try await PreparedTerminalLaunchConfiguration.prepare(launchConfiguration)
            let executable = configuration.codexExecutable
            try await Task.detached(priority: .userInitiated) {
                try trustedExecutableIdentity.validate(executable)
            }.value
            try session.start(preparedConfiguration: preparedConfiguration)
            executableIdentityValidated = true
        } catch {
            throw SpikeE2EFailureCode.codexLaunchFailed
        }
        guard let processIdentifier = session.processIdentifier else {
            if session.isRunning {
                session.forceTerminate()
            }
            throw SpikeE2EFailureCode.codexLaunchFailed
        }
        activeProcessIdentifier = processIdentifier
        return SessionStart(eventCursor: cursor, processIdentifier: processIdentifier)
    }

    func revalidateProfile() async throws {
        guard let validatedProfile else { throw SpikeE2EFailureCode.unsafeProfile }
        let configuration = configuration
        try await Task.detached(priority: .utility) {
            try SpikeE2EProfileValidator.revalidate(configuration, expected: validatedProfile)
        }.value
    }

    func waitForInitialScreen(failure: SpikeE2EFailureCode) async throws -> InitialScreen {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: configuration.stageTimeout)
        while clock.now < deadline {
            let text = session.snapshotText()
            if SpikeE2EScreen.isTrustPrompt(
                text,
                expectedWorkspaceName: configuration.expectedWorkingDirectoryName,
            ) {
                return .trustPrompt
            }
            if SpikeE2EScreen.isReady(text) {
                return .ready
            }
            guard session.isRunning else { throw failure }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw failure
    }

    func waitUntilScreen(
        _ predicate: (String) -> Bool,
        failure: SpikeE2EFailureCode,
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: configuration.stageTimeout)
        while clock.now < deadline {
            if predicate(session.snapshotText()) {
                return
            }
            guard session.isRunning else { throw failure }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw failure
    }

    func waitForEvent(
        after cursor: Int,
        failure: SpikeE2EFailureCode,
        matching predicate: (TerminalEvent) -> Bool,
    ) async throws -> TerminalEvent {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: configuration.stageTimeout)
        while clock.now < deadline {
            if let event = events.dropFirst(cursor).first(where: predicate) {
                return event
            }
            guard session.isRunning else { throw failure }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw failure
    }

    func waitForTermination(
        after cursor: Int,
        failure: SpikeE2EFailureCode,
    ) async throws -> Int32? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: configuration.stageTimeout)
        while clock.now < deadline {
            if let event = events.dropFirst(cursor).first(where: { event in
                if case .terminated = event {
                    return true
                }
                return false
            }) {
                guard case let .terminated(exitCode) = event else { throw failure }
                return exitCode
            }
            // SwiftTerm may observe PTY EOF and clear `isRunning` shortly before
            // its process monitor publishes the authoritative wait status.
            try await Task.sleep(for: .milliseconds(25))
        }
        throw failure
    }

    func cleanupAfterFailure() async {
        guard let activeProcessIdentifier else { return }
        if session.isRunning {
            let cursor = events.count
            session.forceTerminate()
            _ = try? await waitForTermination(after: cursor, failure: .processNotReaped)
        }
        do {
            try await SpikeE2EProcessReaper.waitUntilReaped(
                processIdentifier: activeProcessIdentifier,
                session: session,
                timeout: .seconds(5),
            )
            processReaped = true
        } catch {
            processReaped = false
        }
    }

    func makeReport(
        result: SpikeE2EResult,
        failureCode: SpikeE2EFailureCode?,
    ) throws -> SpikeE2EReport {
        if result == .passed {
            do {
                return try state.finishPassed(reportEvidence)
            } catch {
                return try finishFailed(.unexpectedFailure)
            }
        }
        return try finishFailed(failureCode ?? .unexpectedFailure)
    }

    private var reportEvidence: SpikeE2EReportEvidence {
        SpikeE2EReportEvidence(
            codexVersion: codexVersion,
            executableIdentityValidated: executableIdentityValidated,
            profileIsolationValidated: profileIsolationValidated,
            childWorkingDirectoryValidated: childWorkingDirectoryValidated,
            ephemeralWorkspaceValidated: ephemeralWorkspaceValidated,
            trustPromptHandled: trustPromptHandled,
            terminalSizes: terminalSizes,
            exitCode: exitCode,
            processReaped: processReaped,
            screenDiagnostics: screenDiagnostics,
        )
    }

    private func finishFailed(_ failureCode: SpikeE2EFailureCode) throws -> SpikeE2EReport {
        try state.finishFailed(
            reportEvidence,
            failureCode: failureCode,
        )
    }

    static func elapsedMilliseconds(since date: Date) -> Int {
        Int(max(0, Date().timeIntervalSince(date) * 1000))
    }
}
