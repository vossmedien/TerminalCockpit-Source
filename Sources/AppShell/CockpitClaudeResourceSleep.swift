import ClaudeCLIAdapter
import CodexRuntime
import CoreDomain
import Foundation
import SessionFeature
import TerminalAPI

struct CockpitClaudeSleepCompletion: Sendable {
    let id: String
    let at: Date
}

extension CockpitRootView {
    func readClaudeSleepCompletion(
        _ session: WorkspaceSession, processStart: Date?,
    ) async throws -> CockpitClaudeSleepCompletion {
        guard !ClaudeAccountsController.shared.isAPI(session.accountID),
              CockpitClaudeGoals.goal(for: session.id) == nil,
              let thread = session.threadID.flatMap(UUID.init(uuidString:)) else {
            throw CockpitResourceControlError.sleepProtected
        }
        let directory = URL(fileURLWithPath: session.path)
        let accountDirectory = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        // A lead's waiting loops are no work; every other session keeps all of its tasks.
        let lead = isBoundProjectLead(session)
        return try await Task.detached(priority: .utility) {
            let url = ClaudeTranscriptStore.transcriptURL(
                sessionID: thread, workingDirectory: directory, configurationDirectory: accountDirectory,
            )
            let background = ClaudeBackgroundWorkReader.shared.read(
                transcript: url, processStart: processStart, owner: session.id.rawValue.uuidString,
            )
            guard let transcript = ClaudeTranscript.read(
                sessionID: thread, workingDirectory: directory, configurationDirectory: accountDirectory,
                tailBytes: 1_000_000,
            ), let completed = transcript.confirmedSleepCompletion(backgroundWork: background, waits: { task in
                lead && [.shell, .monitor].contains(task.kind) && SessionBackgroundWaitLoop.isWaitOnly(task.command)
            }, openSince: lead ? processStart : nil),
            let turn = transcript.messages.last(where: { $0.role == .assistant && $0.endsTurn })?.recordID,
            !transcript.isGoalPaused else { throw CockpitResourceControlError.sleepProtected }
            let goal = try JSONEncoder().encode([
                transcript.goalCondition ?? "", transcript.achievedGoal ?? "", String(transcript.hasGoalNotice),
            ])
            return CockpitClaudeSleepCompletion(
                id: "claude-end/" + turn + "/" + CockpitResourceStartRecord.key(for: goal.base64EncodedString()),
                at: completed,
            )
        }.value
    }

    func claudeSleepAnchor(_ session: WorkspaceSession) async throws -> SessionSleepAnchor {
        if let scheduling = automation?.scheduling {
            try await scheduling.refresh()
        }
        guard !CockpitResourceComposition.shared.blocksPassiveRestore(session.id),
              let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let frontend = runtime.lifecycle.existingProcessIdentity,
              let reference = session.persistedReference,
              let revision = await NativeProcessRevision.capture(processIdentifier: frontend.processIdentifier)
        else { throw CockpitResourceControlError.sleepProtected }
        let completion = try await readClaudeSleepCompletion(session, processStart: Self.resourceBirth(frontend))
        guard runtime.lifecycle.existingProcessIdentity == frontend,
              let anchor = SessionSleepAnchor(
                  reference: reference, provider: "claude", runtimeIdentifier: revision, goal: nil,
                  completedTurnID: completion.id, completedAt: completion.at,
              ) else { throw CockpitResourceControlError.bindingChanged }
        return anchor
    }

    func sleepClaudeForResources(_ session: WorkspaceSession, reason: SessionSleepReason) async throws -> Bool {
        try await CockpitTypingLock.tryRun(session.id) {
            let anchor = try await claudeSleepAnchor(session)
            let resources = CockpitResourceComposition.shared
            let local = sleepProtection(session, holdingTypingLock: true)
            guard local.isComplete, local.blockers.isEmpty,
                  reason != .inactivity || Date().timeIntervalSince(SessionSleepEligibility.idleSince(
                      anchor: anchor, lastActivityAt: local.lastActivityAt,
                  )) >= sleepQuietPeriod(for: session),
                  let runtime = runtimeStore.runtime(for: session.id),
                  let frontend = runtime.lifecycle.existingProcessIdentity,
                  let generation = runtime.lifecycle.userInputGeneration,
                  let proof = await Task.detached(priority: .utility, operation: {
                      NativeProcessSleepProof.capture(
                          processIdentifier: frontend.processIdentifier,
                          expectedRevision: anchor.runtimeIdentifier,
                      )
                  }).value else { throw CockpitResourceControlError.sleepProtected }
            let receipt = CockpitSleepEffectReceipt(
                runtime: runtime, frontend: frontend, inputGeneration: generation,
                frontendRevision: anchor.runtimeIdentifier, frontendProof: proof,
            )
            let validate = try claudeSleepValidation(session, anchor: anchor, receipt: receipt)
            let record = try await SessionSleepTransaction.sleep(
                anchor: anchor, reason: reason, persist: resources.persistSleep, validate: validate,
                stopFrontend: { authorization in
                    receipt.frontendStopBegan = true
                    return try await stopResourceFrontend(receipt, validate: authorization)
                }, stopBackend: { authorization in try await authorization(); return .ended },
            )
            guard record.phase == .sleeping else { return false }
            runtime.requiresFreshLaunch = true
            CockpitRunningSessionMemory.record(previous: [session.id.rawValue], current: [])
            return true
        }
    }

    private func claudeSleepValidation(
        _ session: WorkspaceSession, anchor: SessionSleepAnchor, receipt: CockpitSleepEffectReceipt,
    ) throws -> SessionSleepTransaction.Validation {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let requireOriginal: @MainActor () throws -> Void = {
            try Task.checkCancellation()
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            let local = sleepProtection(
                session,
                holdingTypingLock: true,
                ownsFrontendStop: receipt.frontendStopBegan,
            )
            guard local.isComplete, local.blockers.isEmpty,
                  CockpitClaudeGoals.goal(for: session.id) == nil,
                  runtimeStore.runtime(for: session.id) === receipt.runtime,
                  receipt.runtime.lifecycle.userInputGeneration == receipt.inputGeneration,
                  receipt.runtime.lifecycle.existingProcessIdentity == receipt.frontend
                  || (receipt.frontendStopBegan && receipt.runtime.lifecycle.existingProcessIdentity == nil),
                  workspaceSessions.contains(where: { $0.persistedReference.map { anchor.matches(
                      $0,
                      provider: "claude",
                  ) } == true })
            else { throw CockpitResourceControlError.bindingChanged }
        }
        return { @MainActor in
            try requireOriginal()
            let completion = try await readClaudeSleepCompletion(
                session,
                processStart: Self.resourceBirth(receipt.frontend),
            )
            guard completion.id == anchor.completedTurnID, completion.at == anchor.completedAt else {
                throw CockpitResourceControlError.bindingChanged
            }
            try requireOriginal()
        }
    }

    func verifyClaudeResourceResume(_ session: WorkspaceSession, sleeping: SessionSleepRecord) async throws {
        let frontend = runtimeStore.runtime(for: session.id)?.lifecycle.existingProcessIdentity
        let completion = try await readClaudeSleepCompletion(session, processStart: frontend.map(Self.resourceBirth))
        guard completion.id == sleeping.anchor.completedTurnID, completion.at == sleeping.anchor.completedAt else {
            throw CockpitResourceControlError.bindingChanged
        }
    }

    static func resourceBirth(_ identity: TerminalProcessIdentity) -> Date {
        Date(timeIntervalSince1970: Double(identity.seconds) + Double(identity.microseconds) / 1_000_000)
    }
}
