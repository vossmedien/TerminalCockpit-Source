import AppKit
import CodexRuntime
import Darwin
import Foundation
import TerminalAPI

@MainActor
final class SpikeE2ECoordinator {
    struct SessionStart {
        let eventCursor: Int
        let processIdentifier: Int32
    }

    enum InitialScreen {
        case ready
        case trustPrompt
    }

    let configuration: SpikeE2EConfiguration
    let session: any TerminalSession
    let runtimeInspector: CodexRuntimeInspector
    let terminateApplication: @MainActor (Int32) -> Void
    var events: [TerminalEvent] = []
    var state: SpikeE2ERunState
    var codexVersion: String?
    var trustedExecutableIdentity: CodexExecutableIdentity?
    var executableIdentityValidated = false
    var profileIsolationValidated = false
    var childWorkingDirectoryValidated = false
    var ephemeralWorkspaceValidated = false
    var trustPromptHandled = false
    var terminalSizes: [SpikeE2ETerminalSize] = []
    var exitCode: Int32?
    var processReaped = false
    var screenDiagnostics: SpikeE2EScreenDiagnostics?
    var activeProcessIdentifier: Int32?
    var validatedProfile: SpikeE2EValidatedProfile?

    init(
        configuration: SpikeE2EConfiguration,
        session: any TerminalSession,
        runtimeInspector: CodexRuntimeInspector = .init(),
        terminateApplication: @escaping @MainActor (Int32) -> Void = { status in
            if status == EXIT_SUCCESS {
                NSApplication.shared.terminate(nil)
            } else {
                Darwin.exit(status)
            }
        },
    ) {
        self.configuration = configuration
        self.session = session
        self.runtimeInspector = runtimeInspector
        self.terminateApplication = terminateApplication
        state = SpikeE2ERunState(runIdentifier: configuration.runIdentifier)
    }

    func receive(_ event: TerminalEvent) {
        switch event {
        case .started, .resized, .terminated:
            events.append(event)
        case .outputChanged, .titleChanged, .workingDirectoryChanged:
            break
        }
    }

    func run() async {
        let result: SpikeE2EResult
        let failureCode: SpikeE2EFailureCode?
        do {
            try await runWorkflow()
            result = .passed
            failureCode = nil
        } catch {
            result = .failed
            failureCode = (error as? SpikeE2EFailureCode) ?? .unexpectedFailure
            await Task { @MainActor [self] in
                await cleanupAfterFailure()
            }.value
        }

        let report: SpikeE2EReport
        do {
            report = try makeReport(result: result, failureCode: failureCode)
        } catch {
            terminateApplication(EXIT_FAILURE)
            return
        }
        do {
            guard let reportDirectoryIdentity = validatedProfile?.reportDirectory else {
                throw SpikeE2EFailureCode.unsafeProfile
            }
            let reportURL = configuration.reportURL
            try await Task.detached(priority: .utility) {
                try SpikeE2EReportWriter.write(
                    report,
                    to: reportURL,
                    expectedParentIdentity: reportDirectoryIdentity,
                )
            }.value
            terminateApplication(SpikeE2EExitPolicy.status(for: report))
        } catch {
            terminateApplication(EXIT_FAILURE)
        }
    }

    private func runWorkflow() async throws {
        try await perform(.validateProfile) {
            let configuration = configuration
            validatedProfile = try await Task.detached(priority: .utility) {
                try SpikeE2EProfileValidator.validate(configuration)
            }.value
            profileIsolationValidated = true
        }
        try await perform(.verifyCodexVersion) {
            try await verifyCodexVersion()
        }
        let initialScreen = try await perform(.launchTUI) {
            try await launchTUI()
        }
        try await handleTrustPrompt(initialScreen)
        try await perform(.editUnicodeInput) {
            try await verifyUnicodeEditing()
        }
        try await perform(.openModelSwitcher) {
            try await verifyModelSwitcher()
        }
        try await perform(.resizeTerminal) {
            terminalSizes = try await verifyResizing()
        }
        try await perform(.quitCodex) {
            exitCode = try await quitCodex()
        }
        try await perform(.verifyProcessReaping) {
            guard let activeProcessIdentifier else { throw SpikeE2EFailureCode.processNotReaped }
            try await SpikeE2EProcessReaper.waitUntilReaped(
                processIdentifier: activeProcessIdentifier,
                session: session,
                timeout: configuration.stageTimeout,
            )
            processReaped = true
            try await revalidateProfile()
            ephemeralWorkspaceValidated = true
        }
    }

    private func verifyCodexVersion() async throws {
        let metadata: CodexRuntimeMetadata
        do {
            metadata = try await runtimeInspector.inspect(
                executableURL: configuration.codexExecutable,
                environment: configuration.runtimeProfile.environment,
            )
        } catch {
            throw SpikeE2EFailureCode.codexLaunchFailed
        }
        guard metadata.version == SpikeE2EConfiguration.supportedCodexVersion,
              metadata.supportsAppServer,
              metadata.supportsModelSelection,
              metadata.supportsResume,
              metadata.supportsWorkingDirectory,
              let executableIdentity = metadata.executableIdentity
        else {
            throw SpikeE2EFailureCode.codexVersionMismatch
        }
        try await revalidateProfile()
        trustedExecutableIdentity = executableIdentity
        codexVersion = metadata.version
    }

    private func launchTUI() async throws -> InitialScreen {
        try await revalidateProfile()
        session.resizeSurface(to: .init(width: 1120, height: 680))
        let start = try await startCodex(additionalArguments: [])
        do {
            try await SpikeE2EChildWorkingDirectoryVerifier.verify(
                processIdentifier: start.processIdentifier,
                expectedDirectory: configuration.workingDirectory,
            )
            childWorkingDirectoryValidated = true
        } catch {
            throw SpikeE2EFailureCode.childWorkingDirectoryMismatch
        }
        do {
            let screen = try await waitForInitialScreen(failure: .codexLaunchFailed)
            screenDiagnostics = .inspect(
                session.snapshotText(),
                expectedWorkspaceName: configuration.expectedWorkingDirectoryName,
            )
            return screen
        } catch {
            screenDiagnostics = .inspect(
                session.snapshotText(),
                expectedWorkspaceName: configuration.expectedWorkingDirectoryName,
            )
            throw error
        }
    }
}
