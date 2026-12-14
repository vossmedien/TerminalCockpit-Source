import CockpitInboxFeature
import CoreDomain
import CryptoKit
import Foundation
import ProjectFeature
import TerminalAPI

/// One durable attempt per exact failed frontend generation. The reopen consumer owns the
/// stop/relaunch and repeats every binding, draft and STOP check before its effect.
@MainActor
enum CockpitAutoRemoteRecovery {
    static var lastAttemptAt = Date.distantPast
    static var examined = Set<String>()

    static func requestID(session: WorkspaceSession, process: TerminalProcessIdentity) -> String {
        let key = "auto-remote-recovery/v1|\(session.id.rawValue)|\(session.accountID.rawValue)|"
            + "\(session.effectiveHistoryAccountID.rawValue)|\(session.path)|\(session.threadID ?? "")|"
            + "\(process.processIdentifier)|\(process.seconds)|\(process.microseconds)"
        var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        )).uuidString
    }
}

extension CockpitRootView {
    func queueFailedRemoteRecovery() async {
        guard isPrimaryWindow, didBootstrapWorkspace, restorePolicy.recoversRememberedSessions,
              !recoveryDecisionGate.holdsAutomaticWork,
              !CockpitRunningSessionMemory.isTerminating,
              CockpitGlobalStopPolicy.shared.workPermit() != nil,
              Date().timeIntervalSince(CockpitAutoRemoteRecovery.lastAttemptAt) >= 10
        else { return }
        let failed = CodexScreenActivity.shared.failedEndpoints
        let remembered = restorePolicy == .rememberedOnly ? CockpitRunningSessionMemory.load() : []
        for session in workspaceSessions where failed.contains(session.id) && workspaceTiles.isVisible(session.id) {
            guard restorePolicy != .rememberedOnly || remembered.contains(session.id.rawValue),
                  let request = failedRemoteRecoveryRequest(for: session) else { continue }
            let id = request.id
            guard !CockpitSessionReopenControl.inFlight.contains(id),
                  !CockpitAutoRemoteRecovery.examined.contains(id) else { continue }
            do {
                let inbox = SessionReopenInbox(inbox: .standard)
                CockpitAutoRemoteRecovery.lastAttemptAt = Date()
                let receipt = try await Task.detached(priority: .utility) { try inbox.submit(request) }.value
                CockpitAutoRemoteRecovery.examined.insert(id)
                guard receipt.phase == .queued else { return }
                return // At most one backend replacement starts in a ten-second window.
            } catch {
                CockpitOrchestrationLog.logger.notice(
                    "automatic remote recovery held: \(session.id.rawValue, privacy: .public)",
                )
            }
        }
    }

    private func failedRemoteRecoveryRequest(for session: WorkspaceSession) -> SessionReopenRequest? {
        guard orchestration?.nativeGoalStatuses[session.id] != "complete",
              !scopeStopped(session), !CockpitManualGoalPauses.holds(session),
              !requiresImportedSessionReview(session),
              CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil,
              !CockpitTypingLock.isHeld(session.id),
              CockpitRestoreInFlight.sessions.contains(session.id) == false,
              CockpitWorkerLinks.shared.queuedInputs[session.id, default: []].isEmpty,
              !CockpitWorkerLinks.shared.deliveringInputs.contains(session.id),
              ClaudeUnsentMessages.pending[session.id] == nil,
              !questionCenter.all.contains(where: { $0.sessionID == session.id }),
              !ClaudeActivityMonitor.shared.asksInProse(session.id),
              !NativeInstructionJournal.shared.records.values.contains(where: {
                  $0.receipt.target.sessionID == session.id
                      && [.waiting, .sending, .submitted, .unknown].contains($0.receipt.phase)
              }),
              let runtime = runtimeStore.runtime(for: session.id),
              !ClaudeUserInput.typedRecently(runtime.lifecycle.lastUserKeystroke),
              CockpitSessionReopenControl.replaceableRecoveryRemote(session, runtime: runtime),
              let process = runtime.lifecycle.existingProcessIdentity,
              let thread = session.threadID else { return nil }
        return try? SessionReopenRequest(
            id: CockpitAutoRemoteRecovery.requestID(session: session, process: process),
            sessionID: session.id.rawValue.uuidString, accountID: session.accountID.rawValue.uuidString,
            expectedThreadID: thread, expectedWorkingDirectory: session.path, origin: .app,
        )
    }
}
