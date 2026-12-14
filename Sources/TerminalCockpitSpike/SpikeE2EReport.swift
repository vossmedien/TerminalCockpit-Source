import Darwin
import Foundation

enum SpikeE2EResult: String, Codable, Sendable {
    case failed
    case passed
}

enum SpikeE2EStage: String, Codable, CaseIterable, Sendable {
    case validateProfile
    case verifyCodexVersion
    case launchTUI
    case handleTrustPrompt
    case editUnicodeInput
    case openModelSwitcher
    case resizeTerminal
    case quitCodex
    case verifyProcessReaping
}

enum SpikeE2EStageOutcome: String, Codable, Sendable {
    case failed
    case notNeeded
    case passed
}

enum SpikeE2EFailureCode: String, Codable, Error, Sendable {
    case childWorkingDirectoryMismatch
    case codexLaunchFailed
    case codexVersionMismatch
    case invalidConfiguration
    case modelSwitcherFailed
    case processNotReaped
    case quitFailed
    case resizeFailed
    case timeout
    case unexpectedFailure
    case unexpectedTrustPrompt
    case unicodeEditFailed
    case unsafeProfile
}

struct SpikeE2EStageResult: Codable, Equatable, Sendable {
    let stage: SpikeE2EStage
    let outcome: SpikeE2EStageOutcome
    let elapsedMilliseconds: Int
}

struct SpikeE2ETerminalSize: Codable, Equatable, Sendable {
    let columns: Int
    let rows: Int
}

struct SpikeE2EReport: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let runIdentifier: UUID
    let result: SpikeE2EResult
    let startedAt: Date
    let finishedAt: Date
    let codexVersion: String?
    let executableIdentityValidated: Bool
    let profileIsolationValidated: Bool
    let childWorkingDirectoryValidated: Bool
    let ephemeralWorkspaceValidated: Bool
    let promptSubmitted: Bool
    let trustPromptHandled: Bool
    let terminalSizes: [SpikeE2ETerminalSize]
    let exitCode: Int32?
    let processReaped: Bool
    let screenDiagnostics: SpikeE2EScreenDiagnostics?
    let stages: [SpikeE2EStageResult]
    let failureCode: SpikeE2EFailureCode?
}

struct SpikeE2EReportEvidence: Sendable {
    let codexVersion: String?
    let executableIdentityValidated: Bool
    let profileIsolationValidated: Bool
    let childWorkingDirectoryValidated: Bool
    let ephemeralWorkspaceValidated: Bool
    let trustPromptHandled: Bool
    let terminalSizes: [SpikeE2ETerminalSize]
    let exitCode: Int32?
    let processReaped: Bool
    let screenDiagnostics: SpikeE2EScreenDiagnostics?
}

struct SpikeE2ERunState: Sendable {
    let runIdentifier: UUID
    private(set) var startedAt: Date
    private(set) var stageResults: [SpikeE2EStageResult] = []
    private(set) var isFinished = false

    init(runIdentifier: UUID, startedAt: Date = Date()) {
        self.runIdentifier = runIdentifier
        self.startedAt = startedAt
    }

    mutating func record(
        _ stage: SpikeE2EStage,
        outcome: SpikeE2EStageOutcome,
        elapsedMilliseconds: Int,
    ) throws {
        guard !isFinished else { throw SpikeE2EStateError.alreadyFinished }
        guard !stageResults.contains(where: { $0.stage == stage }) else { throw SpikeE2EStateError.duplicateStage }
        guard stageResults.count < SpikeE2EStage.allCases.count,
              SpikeE2EStage.allCases[stageResults.count] == stage
        else { throw SpikeE2EStateError.unexpectedStage }
        stageResults.append(
            SpikeE2EStageResult(
                stage: stage,
                outcome: outcome,
                elapsedMilliseconds: max(0, elapsedMilliseconds),
            ),
        )
    }

    mutating func finishPassed(
        _ evidence: SpikeE2EReportEvidence,
        at finishedAt: Date = Date(),
    ) throws -> SpikeE2EReport {
        guard !isFinished else { throw SpikeE2EStateError.alreadyFinished }
        guard isValidPassedEvidence(evidence, finishedAt: finishedAt) else {
            throw SpikeE2EStateError.invalidPassedReport
        }
        isFinished = true
        return makeReport(result: .passed, evidence: evidence, failureCode: nil, finishedAt: finishedAt)
    }

    mutating func finishFailed(
        _ evidence: SpikeE2EReportEvidence,
        failureCode: SpikeE2EFailureCode,
        at finishedAt: Date = Date(),
    ) throws -> SpikeE2EReport {
        guard !isFinished else { throw SpikeE2EStateError.alreadyFinished }
        isFinished = true
        return makeReport(
            result: .failed,
            evidence: evidence,
            failureCode: failureCode,
            finishedAt: max(finishedAt, startedAt),
        )
    }
}

private extension SpikeE2ERunState {
    func isValidPassedEvidence(
        _ evidence: SpikeE2EReportEvidence,
        finishedAt: Date,
    ) -> Bool {
        let trustOutcome = stageResults.first { $0.stage == .handleTrustPrompt }?.outcome
        return stageResults.map(\.stage) == SpikeE2EStage.allCases
            && stageResults.allSatisfy(isValidPassedStage)
            && evidence.codexVersion == SpikeE2EConfiguration.supportedCodexVersion
            && evidence.executableIdentityValidated
            && evidence.profileIsolationValidated
            && evidence.childWorkingDirectoryValidated
            && evidence.ephemeralWorkspaceValidated
            && evidence.trustPromptHandled == (trustOutcome == .passed)
            && hasValidTerminalSizes(evidence.terminalSizes)
            && evidence.exitCode == 0
            && evidence.processReaped
            && evidence.screenDiagnostics?.containsCodex == true
            && evidence.screenDiagnostics?.containsOpenAI == true
            && evidence.screenDiagnostics?.containsVersion == true
            && finishedAt >= startedAt
    }

    func isValidPassedStage(_ result: SpikeE2EStageResult) -> Bool {
        result.stage == .handleTrustPrompt
            ? result.outcome == .passed || result.outcome == .notNeeded
            : result.outcome == .passed
    }

    func hasValidTerminalSizes(_ sizes: [SpikeE2ETerminalSize]) -> Bool {
        sizes.count == 2
            && sizes.allSatisfy { $0.columns > 0 && $0.rows > 0 }
            && sizes[0] != sizes[1]
    }

    func makeReport(
        result: SpikeE2EResult,
        evidence: SpikeE2EReportEvidence,
        failureCode: SpikeE2EFailureCode?,
        finishedAt: Date,
    ) -> SpikeE2EReport {
        SpikeE2EReport(
            schemaVersion: 4,
            runIdentifier: runIdentifier,
            result: result,
            startedAt: startedAt,
            finishedAt: finishedAt,
            codexVersion: evidence.codexVersion,
            executableIdentityValidated: evidence.executableIdentityValidated,
            profileIsolationValidated: evidence.profileIsolationValidated,
            childWorkingDirectoryValidated: evidence.childWorkingDirectoryValidated,
            ephemeralWorkspaceValidated: evidence.ephemeralWorkspaceValidated,
            promptSubmitted: false,
            trustPromptHandled: evidence.trustPromptHandled,
            terminalSizes: evidence.terminalSizes,
            exitCode: evidence.exitCode,
            processReaped: evidence.processReaped,
            screenDiagnostics: evidence.screenDiagnostics,
            stages: stageResults,
            failureCode: failureCode,
        )
    }
}

enum SpikeE2EStateError: Error, Equatable {
    case alreadyFinished
    case duplicateStage
    case invalidPassedReport
    case unexpectedStage
}

enum SpikeE2EExitPolicy {
    static func status(for report: SpikeE2EReport) -> Int32 {
        report.result == .passed ? EXIT_SUCCESS : EXIT_FAILURE
    }
}
