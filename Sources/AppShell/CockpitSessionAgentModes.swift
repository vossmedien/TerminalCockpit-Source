import CoreDomain
import Foundation
import Observation

/// Tracks the active native agent mode and slash-command goal text per session tile.
@MainActor
@Observable
final class CockpitSessionAgentModes {
    static let shared = CockpitSessionAgentModes()
    nonisolated static let key = "cockpit.sessions.agent-modes"
    static let goalsKey = "cockpit.sessions.slash-goals"

    private(set) var modes: [SessionID: NativeAgentMode] = [:]
    private(set) var activeGoals: [SessionID: String] = [:]
    @ObservationIgnored private var stagedDrafts: [UUID: (mode: NativeAgentMode, skipInterview: Bool)] = [:]
    @ObservationIgnored private var stagedDirectStart: (
        accountID: AccountID, mode: NativeAgentMode, skipInterview: Bool,
    )?
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        let storedModes = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
        modes = Dictionary(uniqueKeysWithValues: storedModes.compactMap { rawID, rawMode in
            guard let uuid = UUID(uuidString: rawID), let mode = NativeAgentMode(rawValue: rawMode),
                  mode != .standard else { return nil }
            return (SessionID(rawValue: uuid), mode)
        })
        let storedGoals = defaults.dictionary(forKey: Self.goalsKey) as? [String: String] ?? [:]
        activeGoals = Dictionary(uniqueKeysWithValues: storedGoals.compactMap { rawID, goal in
            let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let uuid = UUID(uuidString: rawID), !trimmed.isEmpty else { return nil }
            return (SessionID(rawValue: uuid), trimmed)
        })
    }

    func mode(for sessionID: SessionID) -> NativeAgentMode? {
        modes[sessionID]
    }

    func effectiveMode(for sessionID: SessionID, link: WorkerLink? = nil) -> NativeAgentMode {
        modes[sessionID] ?? link?.contract?.agentMode ?? .standard
    }

    func set(_ mode: NativeAgentMode?, for sessionID: SessionID) {
        let normalized = mode == .standard ? nil : mode
        guard modes[sessionID] != normalized else { return }
        modes[sessionID] = normalized
        saveModes()
    }

    func activeGoal(for sessionID: SessionID) -> String? {
        activeGoals[sessionID]
    }

    func setActiveGoal(_ goal: String?, for sessionID: SessionID) {
        let trimmed = goal?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed?.isEmpty == false ? trimmed : nil
        guard activeGoals[sessionID] != normalized else { return }
        activeGoals[sessionID] = normalized
        saveGoals()
    }

    func stageDraftMode(requestID: UUID, mode: NativeAgentMode, skipInterview: Bool) {
        stagedDrafts[requestID] = (mode, skipInterview)
    }

    func takeDraftMode(requestID: UUID) -> (mode: NativeAgentMode, skipInterview: Bool)? {
        stagedDrafts.removeValue(forKey: requestID)
    }

    func stageDirectStart(accountID: AccountID, mode: NativeAgentMode, skipInterview: Bool) {
        stagedDirectStart = (accountID, mode, skipInterview)
    }

    func takeDirectStart(accountID: AccountID) -> (mode: NativeAgentMode, skipInterview: Bool)? {
        guard let staged = stagedDirectStart, staged.accountID == accountID else { return nil }
        stagedDirectStart = nil
        return (staged.mode, staged.skipInterview)
    }

    @discardableResult
    static func retain(sessions: Set<SessionID>, defaults: UserDefaults) -> Int {
        if defaults === UserDefaults.cockpit {
            return shared.retain(sessions: sessions)
        }
        return CockpitSessionAgentModes(defaults: defaults).retain(sessions: sessions)
    }

    /// Collapses newlines and control characters into single spaces for one-line PTY `/goal` input.
    nonisolated static func sanitizedSlashGoal(_ goal: String) -> String {
        goal
            .split { $0.isNewline || $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    func retain(sessions: Set<SessionID>) -> Int {
        let droppedModes = modes.keys.filter { !sessions.contains($0) }
        for id in droppedModes {
            modes[id] = nil
        }
        if !droppedModes.isEmpty {
            saveModes()
        }
        let droppedGoals = activeGoals.keys.filter { !sessions.contains($0) }
        for id in droppedGoals {
            activeGoals[id] = nil
        }
        if !droppedGoals.isEmpty {
            saveGoals()
        }
        return droppedModes.count + droppedGoals.count
    }

    /// Nonisolated lookup for launch builders (`SessionChecklistSetting`, off-main launch prep).
    nonisolated static func storedMode(
        for sessionID: SessionID?,
        defaults: UserDefaults = .cockpit,
    ) -> NativeAgentMode? {
        guard let sessionID else { return nil }
        let keyString = sessionID.rawValue.uuidString
        guard let dict = defaults.object(forKey: key) as? NSDictionary,
              let raw = (dict[keyString] ?? dict[keyString.lowercased()]) as? String else { return nil }
        return NativeAgentMode(rawValue: raw)
    }

    private func saveModes() {
        let encoded = Dictionary(uniqueKeysWithValues: modes.map { ($0.key.rawValue.uuidString, $0.value.rawValue) })
        defaults.set(encoded, forKey: Self.key)
    }

    private func saveGoals() {
        let encoded = Dictionary(uniqueKeysWithValues: activeGoals.map { ($0.key.rawValue.uuidString, $0.value) })
        defaults.set(encoded, forKey: Self.goalsKey)
    }

    func resolveWorkerLaunchMode(
        agentMode: NativeAgentMode?, spendingDelegation: String, startsInPlan: Bool, skipInterview: Bool,
        tile: SessionID,
    ) -> (mode: NativeAgentMode, skipInterview: Bool, previousMode: NativeAgentMode?) {
        let staged: (mode: NativeAgentMode, skipInterview: Bool)? =
            if spendingDelegation.hasPrefix("new-session-"),
            let requestUUID =
            UUID(uuidString: String(spendingDelegation.dropFirst("new-session-".count))) {
                takeDraftMode(requestID: requestUUID)
            } else {
                nil
            }
        let effectiveMode = agentMode ?? staged?.mode ?? (startsInPlan ? .plan : .standard)
        let effectiveSkip = (agentMode == nil || agentMode == staged?.mode)
            ? (staged?.skipInterview ?? skipInterview) : skipInterview
        let previousMode = mode(for: tile)
        set(effectiveMode, for: tile)
        return (effectiveMode, effectiveSkip, previousMode)
    }

    func withPendingSlashGoal<T>(
        _ goal: String, for sessionID: SessionID, operation: () async throws -> T,
    ) async throws -> T {
        let previousGoal = activeGoal(for: sessionID)
        let previousMode = mode(for: sessionID)
        setActiveGoal(goal, for: sessionID)
        set(.goal, for: sessionID)
        do {
            return try await operation()
        } catch {
            setActiveGoal(previousGoal, for: sessionID)
            set(previousMode, for: sessionID)
            throw error
        }
    }

    func clearingSlashGoal<T>(for sessionID: SessionID, operation: () async throws -> T) async throws -> T {
        let previousGoal = activeGoal(for: sessionID)
        let previousMode = mode(for: sessionID)
        setActiveGoal(nil, for: sessionID)
        if previousMode == .goal {
            set(nil, for: sessionID)
        }
        do {
            return try await operation()
        } catch {
            setActiveGoal(previousGoal, for: sessionID)
            set(previousMode, for: sessionID)
            throw error
        }
    }
}

extension CockpitRootView {
    func setAntigravityGoal(
        _ goal: String, in session: WorkspaceSession, stillWanted: (() -> Bool)?,
    ) async throws -> SessionGoalDelivery {
        let clean = CockpitSessionAgentModes.sanitizedSlashGoal(goal)
        guard !clean.isEmpty, runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else {
            throw NativeControlError(String(localized: "Zielzustand nicht bestätigt", bundle: .main))
        }
        let modes = CockpitSessionAgentModes.shared
        if clean.caseInsensitiveCompare("clear") == .orderedSame {
            try await modes.clearingSlashGoal(for: session.id) {
                try await typeGoalCommand("/goal clear", into: session.id, stillWanted: stillWanted)
            }
        } else {
            try await modes.withPendingSlashGoal(clean, for: session.id) {
                try await typeGoalCommand("/goal \(clean)", into: session.id, stillWanted: stillWanted)
            }
        }
        return .typed
    }

    func endAntigravityGoal(
        _ session: WorkspaceSession, expectedObjective: String?, waitsForTurnEnd: Bool,
    ) async throws {
        if expectedObjective != nil {
            try Self.requireObjective(
                expectedObjective, current: CockpitSessionAgentModes.shared.activeGoal(for: session.id),
            )
        }
        try await CockpitSessionAgentModes.shared.clearingSlashGoal(for: session.id) {
            guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else { return }
            let binding = SessionGoalBinding(session), lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
            let pid = lifecycle?.processIdentifier, generation = lifecycle?.userInputGeneration
            let deadline = waitsForTurnEnd ? CockpitSessionGoalEnd.ownEndGrace : CockpitSessionInputs.goalDeadline
            try await typeGoalCommand("/goal clear", into: session.id, deadline: deadline, waitsOnDialog: false) {
                let current = runtimeStore.runtime(for: session.id)?.lifecycle
                return current === lifecycle && current?.processIdentifier == pid
                    && current?.userInputGeneration == generation
                    && workspaceSessions.contains { $0.id == session.id && binding.matches($0) }
            }
        }
    }
}
