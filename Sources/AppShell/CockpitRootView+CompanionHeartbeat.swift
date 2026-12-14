import AppKit
import CompanionAPI
import CompanionFeature
import CoreDomain
import Foundation

extension CockpitRootView {
    /// Keep the phone's online signal alive even if a full CloudKit sync is still awaiting a read.
    func publishCompanionHeartbeat() async {
        await CompanionSyncCoordinator.forWindow(windowRegistry).publishHeartbeat(
            dependencies: companionSyncDependencies(),
        )
    }

    /// Records came over the direct lane (ADR 0064, point 8): read now instead of at the next second or tick.
    func companionLaneArrived() async {
        await CompanionSyncCoordinator.forWindow(windowRegistry).laneArrived(
            dependencies: companionSyncDependencies(),
        )
    }

    /// Original native-work reads can wait on a busy CLI. Their cache expires independently.
    func refreshCompanionBindings() async {
        await CompanionSyncCoordinator.forWindow(windowRegistry).refreshBindings(
            dependencies: companionSyncDependencies(),
        )
    }

    func companionSyncDependencies(
        for companion: CockpitCompanion = .shared,
    ) -> CompanionSyncCoordinator.Dependencies {
        .init(
            isPrimaryWindow: { isPrimaryWindow },
            level: { companion.level },
            isPairing: { companion.isPairing },
            isPairingActive: { companion.pairingState == .active },
            pairingAllowsSync: { await companion.pairingAllowsSync() },
            takeMissingPairNotice: { companion.takeMissingPairNotice() },
            showMissingPairNotice: { companionMissingPairNotice() },
            notePairingMayHaveChanged: { companion.notePairingMayHaveChanged() },
            bridgeHasError: { companion.bridge.lastError != nil },
            demandsEvents: { CockpitLeitstand.shared.demandedAreas.contains(.events) },
            laneHasWaiting: { companion.laneTransport?.hasWaiting == true },
            runImageCleanup: { CompanionImageCleanup.runHourly() },
            refreshHistory: { refreshCompanionHistory() },
            clearHistory: { CockpitCompanionHistory.shared.refresh([]) { _ in [] } },
            settleQueuedInstructions: { settleQueuedCompanionInstructions() },
            hasWatchedQueuedInstructions: { !CockpitCompanionQueuedInstructions.watched().isEmpty },
            refreshProjectLeadReplies: { refreshCompanionProjectLeadReplies() },
            refreshBindings: { await refreshCompanionBindingSnapshots() },
            refreshQuestionCenter: { refreshQuestionCenter(now: $0) },
            companionQuestions: { companionQuestions(now: $0) },
            publishQuestions: { await companion.bridge.publishQuestions($0, level: $1, now: $2) },
            appBuild: { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?" },
            macName: { CompanionMacName.value },
            dashboardURL: { LeitstandSetting.companionDashboardURL },
            mirror: companionMirrorSources(),
            bridge: companionBridgeOperations(for: companion),
            dispatch: companionCommandDispatch(),
        )
    }

    private func companionMirrorSources() -> CompanionSyncCoordinator.MirrorSources {
        .init(
            allWorkspaceSessions: { allWorkspaceSessions },
            isVisibleSession: { workspaceTiles.isVisible($0) },
            isRunningSession: { runtimeStore.runtime(for: $0)?.lifecycle.isRunning == true },
            askingSessionIDs: { Set(questionCenter.all.map(\.sessionID)) },
            sessionInputs: { companionSessionInputs() },
            projectSessions: { companionSessions(in: $0, inputs: $1) },
            retainSessionMemo: { CockpitCompanionRows.memo.retain($0) },
            orchestratorSnapshot: { await companionOrchestrator(now: $0) },
            chatMessages: { companionSnapshotChatMessages() },
            inboxEvents: { companionInboxEvents(now: $0) },
        )
    }

    private func companionBridgeOperations(for companion: CockpitCompanion) -> CompanionSyncCoordinator
        .BridgeOperations {
        .init(
            setDashboardURL: { companion.bridge.dashboardURL = $0 },
            publishHeartbeat: { await companion.bridge.publishHeartbeat(macName: $0, appBuild: $1, level: $2) },
            syncBridge: { snapshot, level, execute, voice, bound in
                await companion.bridge.sync(
                    snapshot, level: level, receives: false,
                    execute: execute, executeVoice: voice, executeBound: bound,
                )
            },
            receiveBridge: { level, execute, voice, bound in
                await companion.bridge.receive(
                    level: level, execute: execute, executeVoice: voice, executeBound: bound,
                )
            },
            notePacer: { report, now, retry in
                let pacer = CockpitCompanionReceivePacer.shared
                pacer.note(report, at: now)
                pacer.keepPace(retry)
            },
            noteInterruptedChats: { await noteInterruptedCompanionChats(companion.bridge) },
        )
    }

    private func companionMissingPairNotice() {
        projectNotice = ProjectNotice(
            title: String(localized: "iPhone-Kopplung nötig", bundle: .main),
            message: String(
                localized: """
                Der iPhone-Companion ist eingeschaltet, aber noch nicht sicher gekoppelt. \
                Einstellungen › iPhone-Companion › iPhone koppeln …
                """,
                bundle: .main,
            ),
        )
    }

    private func companionSnapshotChatMessages() -> [CompanionChatMessage] {
        let messages = (orchestration?.chatMessages ?? []).filter { !$0.isCockpitEvent }.map(companionChatMessage)
            + companionProjectLeadReplyMessages()
        let unique = messages.reduce(into: [UUID: CompanionChatMessage]()) { $0[$1.messageID] = $1 }
        return Array(unique.values)
    }
}
