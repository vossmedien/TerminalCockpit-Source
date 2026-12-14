import Foundation
import Observation

@MainActor
@Observable
public final class CockpitRecoveryDecisionGate {
    public enum Resolution: Equatable, Sendable {
        case awaitingDecision
        case restoreSessions
        case restoreRemembered
        case openSafely
    }

    public private(set) var resolution: Resolution
    /// The previous run left its launch marker: the hold says so, and "Alles fortsetzen" then
    /// reopens only the remembered cohort.
    public let previousLaunchCrashed: Bool
    /// When this launch began; a release request written before it is from an earlier run.
    public let createdAt: Date
    /// "Sicher öffnen" keeps automatic work held until "Wartende Arbeit fortsetzen".
    public private(set) var heldWorkReleased: Bool
    /// Counted once after the workspace loaded; nil until then.
    public var heldWork: CockpitHeldLaunchWork?
    /// The bootstrap and a release during it may both reach the remembered resume; it runs once.
    @ObservationIgnored private var launchResumeClaimed = false

    /// `holdsAtLaunch`: the app composes the gate so that a launch resumes nothing by itself until
    /// the user releases it. Without it the old automatic launch stays.
    public init(previousLaunchCrashed: Bool, holdsAtLaunch: Bool = false, createdAt: Date = Date()) {
        self.previousLaunchCrashed = previousLaunchCrashed
        self.createdAt = createdAt
        heldWorkReleased = !holdsAtLaunch
        // A stale launch marker must not hold every independent session and Goal. The
        // crash path reopens only the durable cohort recorded as running before exit.
        resolution = holdsAtLaunch ? .awaitingDecision : Self.automaticResolution(crashed: previousLaunchCrashed)
    }

    public var requiresDecision: Bool {
        resolution == .awaitingDecision
    }

    /// The one question every automatic path asks before it takes, starts, wakes or sends anything.
    /// The user's own single actions (opening a tile, typing a message) never ask it.
    public var holdsAutomaticWork: Bool {
        requiresDecision || canReleaseHeldWork
    }

    /// Returns at once when nothing is held, else when the user releases the hold. Event-driven
    /// (Observation), no polling; a cancelled waiter returns with the next change of the gate.
    public func waitUntilAutomaticWorkReleased() async {
        while holdsAutomaticWork, !Task.isCancelled {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                withObservationTracking {
                    _ = holdsAutomaticWork
                } onChange: {
                    continuation.resume()
                }
            }
        }
    }

    /// Only the held safe mode has waiting work left to release.
    public var canReleaseHeldWork: Bool {
        resolution == .openSafely && !heldWorkReleased
    }

    /// "Alles fortsetzen": the automatic launch the hold deferred.
    @discardableResult
    public func chooseRestoreSessions() -> Bool {
        guard resolve(with: Self.automaticResolution(crashed: previousLaunchCrashed)) else { return false }
        heldWorkReleased = true
        return true
    }

    @discardableResult
    public func chooseOpenSafely() -> Bool {
        resolve(with: .openSafely)
    }

    /// "Wartende Arbeit fortsetzen" after "Sicher öffnen": the backlog runs, remembered sessions stay closed.
    @discardableResult
    public func releaseHeldWork() -> Bool {
        guard canReleaseHeldWork else { return false }
        heldWorkReleased = true
        return true
    }

    func claimLaunchResume() -> Bool {
        guard !launchResumeClaimed else { return false }
        launchResumeClaimed = true
        return true
    }

    var restorePolicy: WorkspaceRestorePolicy {
        switch resolution {
        case .awaitingDecision:
            .awaitingDecision
        case .restoreSessions:
            .automatic
        case .restoreRemembered:
            .rememberedOnly
        case .openSafely:
            .safe
        }
    }

    private static func automaticResolution(crashed: Bool) -> Resolution {
        crashed ? .restoreRemembered : .restoreSessions
    }

    private func resolve(with resolution: Resolution) -> Bool {
        guard self.resolution == .awaitingDecision else { return false }
        self.resolution = resolution
        return true
    }
}

/// What the launch hold keeps waiting, counted without taking anything (sheet text only).
public struct CockpitHeldLaunchWork: Equatable, Sendable {
    public var rememberedSessions: Int
    public var approvedStarts: Int
    public var delegationRequests: Int
    public var coordinatorWasRunning: Bool

    public init(
        rememberedSessions: Int = 0, approvedStarts: Int = 0, delegationRequests: Int = 0,
        coordinatorWasRunning: Bool = false,
    ) {
        self.rememberedSessions = rememberedSessions
        self.approvedStarts = approvedStarts
        self.delegationRequests = delegationRequests
        self.coordinatorWasRunning = coordinatorWasRunning
    }

    /// One sentence naming only what is there.
    var summary: String {
        var parts = countedParts
        if coordinatorWasRunning {
            parts.append(String(localized: "der zuvor aktive Koordinator", bundle: .main))
        }
        guard let last = parts.popLast() else {
            return String(localized: "Aus dem letzten Lauf wartet nichts.", bundle: .main)
        }
        let list = parts.isEmpty ? last
            : parts.joined(separator: ", ") + " " + String(localized: "und", bundle: .main) + " " + last
        return String(localized: "Es wartet: \(list).", bundle: .main)
    }

    private var countedParts: [String] {
        var parts: [String] = []
        if rememberedSessions > 0 {
            parts.append(rememberedSessions == 1
                ? String(localized: "1 zuvor laufende Session", bundle: .main)
                : String(localized: "\(rememberedSessions) zuvor laufende Sessions", bundle: .main))
        }
        if approvedStarts > 0 {
            parts.append(approvedStarts == 1
                ? String(localized: "1 freigegebener Start", bundle: .main)
                : String(localized: "\(approvedStarts) freigegebene Starts", bundle: .main))
        }
        if delegationRequests > 0 {
            parts.append(delegationRequests == 1
                ? String(localized: "1 Delegationsanfrage", bundle: .main)
                : String(localized: "\(delegationRequests) Delegationsanfragen", bundle: .main))
        }
        return parts
    }
}
