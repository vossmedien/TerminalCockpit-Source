import CoreDomain
import DesignSystem
import Foundation
import InstructionFeature
import PersistenceAPI
import SessionFeature
import SwiftUI

struct WorkspaceRestorationFailure: Equatable, Sendable {
    enum Recovery: Equatable, Sendable {
        case authenticate
        case repairWorkingDirectory
        case none
    }

    let message: String
    let recovery: Recovery
    /// The project exists but the tile's own folder is gone, e.g. a worktree removed after its
    /// integration: nothing failed, the tile is finished and only needs closing.
    var workingDirectoryRemoved = false
}

struct WorkspaceSession: Identifiable, Sendable {
    enum Restoration: Equatable, Sendable {
        case none
        case pending
        case failed(WorkspaceRestorationFailure)

        static func failed(_ message: String) -> Self {
            .failed(WorkspaceRestorationFailure(message: message, recovery: .none))
        }
    }

    enum Activity: Sendable {
        case running
        case waiting
        case ready
        case starting
        case stopping
        case exited
        case failed

        var title: String {
            switch self {
            case .running: String(localized: "Läuft", bundle: .main)
            case .waiting: String(localized: "Wartet", bundle: .main)
            case .ready: String(localized: "Bereit", bundle: .main)
            case .starting: String(localized: "Startet", bundle: .main)
            case .stopping: String(localized: "Stoppt", bundle: .main)
            case .exited: String(localized: "Beendet", bundle: .main)
            case .failed: String(localized: "Fehler", bundle: .main)
            }
        }

        var symbol: String {
            switch self {
            case .running: "play.circle.fill"
            case .waiting: "hourglass.circle.fill"
            case .ready: "checkmark.circle.fill"
            case .starting: "arrow.trianglehead.2.clockwise.rotate.90.circle.fill"
            case .stopping: "stop.circle.fill"
            case .exited: "rectangle.portrait.and.arrow.forward.fill"
            case .failed: "exclamationmark.triangle.fill"
            }
        }

        var color: Color {
            switch self {
            case .running: .green
            case .waiting: .orange
            case .ready: .secondary
            case .starting: .blue
            case .stopping: .orange
            case .exited: .secondary
            case .failed: .red
            }
        }
    }

    let id: SessionID
    let threadID: String?
    let projectID: ProjectID
    let accountID: AccountID
    let historyAccountID: AccountID?
    let provider: RuntimeProviderID

    var effectiveHistoryAccountID: AccountID {
        historyAccountID ?? accountID
    }

    let project: String
    let session: String
    let account: String
    let model: String
    let reasoning: String
    let permissions: SessionPermissionConfiguration
    let memory: MemoryPackConfiguration
    // Legacy persistence passthrough only. Never use for UI or Codex launch configuration.
    let computerUsePolicy: ComputerUseSessionPolicy
    let path: String
    let activity: Activity
    let instructions: InstructionSnapshot
    let transcript: [TerminalPreviewLine]
    let updatedAt: Date
    /// The native conversation's last activity, kept apart from this app record's `updatedAt`:
    /// opening or reattaching a tile must not move its chat to the top of the list.
    let lastActivityAt: Date?
    let restoration: Restoration
    let handoffOrigin: PersistedHandoffOrigin?

    /// What the chat list sorts and dates by: the native activity when known, else the record time.
    var displayedActivityAt: Date {
        lastActivityAt ?? updatedAt
    }

    init(
        id: SessionID,
        threadID: String?,
        projectID: ProjectID,
        accountID: AccountID,
        historyAccountID: AccountID? = nil,
        project: String,
        session: String,
        account: String,
        model: String,
        reasoning: String,
        permissions: SessionPermissionConfiguration = .safeDefault,
        memory: MemoryPackConfiguration = .disabled,
        computerUsePolicy: ComputerUseSessionPolicy = .off,
        path: String,
        activity: Activity,
        instructions: InstructionSnapshot = .empty,
        transcript: [TerminalPreviewLine],
        updatedAt: Date = Date(),
        lastActivityAt: Date? = nil,
        restoration: Restoration = .none,
        handoffOrigin: PersistedHandoffOrigin? = nil,
        provider: RuntimeProviderID? = nil,
    ) {
        self.id = id
        self.threadID = threadID
        self.projectID = projectID
        self.accountID = accountID
        self.historyAccountID = historyAccountID
        self.provider = provider ?? Self.inferProvider(accountID: accountID)
        self.project = project
        self.session = session
        self.account = account
        self.model = model
        self.reasoning = reasoning
        self.permissions = permissions
        self.memory = memory
        self.computerUsePolicy = computerUsePolicy
        self.path = path
        self.activity = activity
        self.instructions = instructions
        self.transcript = transcript
        self.updatedAt = updatedAt
        self.lastActivityAt = lastActivityAt
        self.restoration = restoration
        self.handoffOrigin = handoffOrigin
    }
}

struct TerminalPreviewLine: Identifiable, Sendable {
    enum Tone: Sendable {
        case accent
        case success
        case warning
        case primary
        case secondary
    }

    let id = UUID()
    let text: String
    let tone: Tone
}

extension WorkspaceSession {
    nonisolated var isClaudeSession: Bool {
        provider == .claude
    }

    nonisolated var isOpenCodeSession: Bool {
        provider == .openCode
    }

    nonisolated var providerDescriptor: RuntimeProviderDescriptor {
        RuntimeProviderDescriptor.resolved(provider)
    }

    nonisolated static func inferProvider(
        accountID: AccountID,
        defaults: UserDefaults = .cockpit,
        retiredClaude: (AccountID) -> Bool = ClaudeRetiredAccounts.containsSnapshot,
    ) -> RuntimeProviderID {
        if OpenCodeSessionSupport.isOpenCodeAccount(accountID, defaults: defaults) {
            return .openCode
        }
        if AntigravitySessionSupport.isAntigravityAccount(accountID, defaults: defaults) {
            return .antigravity
        }
        if isClaudeAccount(accountID, defaults: defaults, retiredClaude: retiredClaude) {
            return .claude
        }
        return .codex
    }

    private nonisolated static func isClaudeAccount(
        _ accountID: AccountID,
        defaults: UserDefaults,
        retiredClaude: (AccountID) -> Bool,
    ) -> Bool {
        accountID == ClaudeSessionSupport.accountID
            || retiredClaude(accountID)
            || ClaudeAccountPersistenceCache.contains(accountID, defaults: defaults)
    }

    var threadKey: CodexThreadKey? {
        threadID.map { CodexThreadKey(accountID: accountID, threadID: $0) }
    }

    var restorationFailure: WorkspaceRestorationFailure? {
        if case let .failed(failure) = restoration {
            return failure
        }
        return nil
    }

    var hasRestorationFailure: Bool {
        restorationFailure != nil
    }

    var hasRemovedWorkingDirectory: Bool {
        restorationFailure?.workingDirectoryRemoved == true
    }

    var needsWorkingDirectoryRepair: Bool {
        restorationFailure?.recovery == .repairWorkingDirectory
    }
}

/// The grid compares its sessions to skip re-rendering unchanged tiles (`WorkspaceOverview+Equatable`).
extension WorkspaceSession: Equatable {}

extension TerminalPreviewLine: Equatable {}

private enum ClaudeAccountPersistenceCache {
    private struct DecodedAccount: Decodable {
        let id: AccountID
    }

    private struct Cache {
        let accountsRaw: Data?
        let apiIDsRaw: [String]?
        let ids: Set<AccountID>
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var cache: Cache?

    static func contains(_ id: AccountID, defaults: UserDefaults) -> Bool {
        let accountsRaw = defaults.data(forKey: "cockpit.claude.accounts")
        let apiIDsRaw = defaults.stringArray(forKey: "cockpit.claude.api-account-identities")
        if let cached = lock.withLock({
            cache.flatMap { $0.accountsRaw == accountsRaw && $0.apiIDsRaw == apiIDsRaw ? $0.ids : nil }
        }) {
            return cached.contains(id)
        }
        let accounts = accountsRaw.flatMap { try? JSONDecoder().decode([DecodedAccount].self, from: $0) } ?? []
        let apiIDs = (apiIDsRaw ?? []).compactMap { UUID(uuidString: $0).map(AccountID.init(rawValue:)) }
        let ids = Set(accounts.map(\.id)).union(apiIDs)
        lock.withLock {
            cache = Cache(accountsRaw: accountsRaw, apiIDsRaw: apiIDsRaw, ids: ids)
        }
        return ids.contains(id)
    }
}
