import CoreGraphics
import Foundation

@MainActor
extension SpikeE2ECoordinator {
    func handleTrustPrompt(_ initialScreen: InitialScreen) async throws {
        let startedAt = Date()
        switch initialScreen {
        case .ready:
            try state.record(.handleTrustPrompt, outcome: .notNeeded, elapsedMilliseconds: 0)
        case .trustPrompt:
            try await acceptTrustPrompt(startedAt: startedAt)
        }
    }

    func verifyUnicodeEditing() async throws {
        let components = ["TC_E2E_01461", "Grüße", "José"]
        do {
            try await typeText(components.joined(separator: " "), keyInterval: .milliseconds(50))
            try await waitUntilScreen(
                { screen in components.allSatisfy(screen.contains) },
                failure: .unicodeEditFailed,
            )
            try session.send(Data([0x15]))
            try await waitUntilScreen(
                { screen in components.allSatisfy { !screen.contains($0) } },
                failure: .unicodeEditFailed,
            )
        } catch let error as SpikeE2EFailureCode {
            screenDiagnostics = .inspect(
                session.snapshotText(),
                expectedWorkspaceName: configuration.expectedWorkingDirectoryName,
            )
            throw error
        } catch {
            screenDiagnostics = .inspect(
                session.snapshotText(),
                expectedWorkspaceName: configuration.expectedWorkingDirectoryName,
            )
            throw SpikeE2EFailureCode.unicodeEditFailed
        }
    }

    func verifyModelSwitcher() async throws {
        do {
            try await typeText("/model", keyInterval: .milliseconds(50))
            try session.send(Data([0x0D]))
            try await waitUntilScreen(SpikeE2EScreen.isModelSwitcher, failure: .modelSwitcherFailed)
            try session.send(Data([0x1B]))
            try await waitUntilScreen(
                { SpikeE2EScreen.isReady($0) && !SpikeE2EScreen.isModelSwitcher($0) },
                failure: .modelSwitcherFailed,
            )
        } catch let error as SpikeE2EFailureCode {
            screenDiagnostics = .inspect(
                session.snapshotText(),
                expectedWorkspaceName: configuration.expectedWorkingDirectoryName,
            )
            throw error
        } catch {
            screenDiagnostics = .inspect(
                session.snapshotText(),
                expectedWorkspaceName: configuration.expectedWorkingDirectoryName,
            )
            throw SpikeE2EFailureCode.modelSwitcherFailed
        }
    }

    func verifyResizing() async throws -> [SpikeE2ETerminalSize] {
        let first = try await resize(to: .init(width: 900, height: 560), excluding: nil)
        let second = try await resize(to: .init(width: 1200, height: 760), excluding: first)
        return [first, second]
    }

    func quitCodex() async throws -> Int32? {
        let cursor = events.count
        do {
            // Escape from the model picker may restore its slash command in the
            // editor. Clear any residual input before issuing the exit command.
            try session.send(Data([0x15]))
            try await typeText("/quit", keyInterval: .milliseconds(50))
            try session.send(Data([0x0D]))
            let code = try await waitForTermination(after: cursor, failure: .quitFailed)
            exitCode = code
            guard code == 0 else { throw SpikeE2EFailureCode.quitFailed }
            return code
        } catch let error as SpikeE2EFailureCode {
            captureScreenDiagnostics()
            throw error
        } catch {
            captureScreenDiagnostics()
            throw SpikeE2EFailureCode.quitFailed
        }
    }

    private func captureScreenDiagnostics() {
        screenDiagnostics = .inspect(
            session.snapshotText(),
            expectedWorkspaceName: configuration.expectedWorkingDirectoryName,
        )
    }
}

private extension SpikeE2ECoordinator {
    func acceptTrustPrompt(startedAt: Date) async throws {
        guard configuration.allowEphemeralTrustPrompt else {
            try? recordTrustFailure(startedAt: startedAt)
            throw SpikeE2EFailureCode.unexpectedTrustPrompt
        }
        do {
            try await revalidateProfile()
            try session.send(Data([0x0D]))
            try await waitUntilScreen(SpikeE2EScreen.isReady, failure: .codexLaunchFailed)
            screenDiagnostics = .inspect(
                session.snapshotText(),
                expectedWorkspaceName: configuration.expectedWorkingDirectoryName,
            )
            trustPromptHandled = true
            try state.record(
                .handleTrustPrompt,
                outcome: .passed,
                elapsedMilliseconds: Self.elapsedMilliseconds(since: startedAt),
            )
        } catch {
            try? recordTrustFailure(startedAt: startedAt)
            throw error
        }
    }

    func recordTrustFailure(startedAt: Date) throws {
        try state.record(
            .handleTrustPrompt,
            outcome: .failed,
            elapsedMilliseconds: Self.elapsedMilliseconds(since: startedAt),
        )
    }

    func resize(
        to size: CGSize,
        excluding prior: SpikeE2ETerminalSize?,
    ) async throws -> SpikeE2ETerminalSize {
        let cursor = events.count
        session.resizeSurface(to: size)
        let event = try await waitForEvent(after: cursor, failure: .resizeFailed) { event in
            guard case let .resized(columns, rows) = event else { return false }
            return columns > 0 && rows > 0 && prior != .init(columns: columns, rows: rows)
        }
        guard case let .resized(columns, rows) = event else { throw SpikeE2EFailureCode.resizeFailed }
        return SpikeE2ETerminalSize(columns: columns, rows: rows)
    }
}
