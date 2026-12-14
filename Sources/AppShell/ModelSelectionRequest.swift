import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import SessionFeature

struct PendingModelSelection: Identifiable {
    enum Purpose {
        case newSession
        /// A project-independent chat: its folder is made on start, so the sheet shows none.
        case newChat
        case existingSession(ProjectSessionReference)
    }

    let id = UUID()
    let session: WorkspaceSession
    let purpose: Purpose
    let newSessionPermissions: SessionPermissionConfiguration
    let newSessionMemory: MemoryPackConfiguration
    let availableAccounts: [CodexAccountDescriptor]
    let accountID: AccountID
    let projectRootPath: String
    let recentWorkingDirectories: [String]
    /// API-key accounts of DeepSeek, shown under their own provider.
    var deepSeekAccountIDs: Set<AccountID> = []
    /// API-key accounts of xAI, shown under their own provider.
    var xAIAccountIDs: Set<AccountID> = []
    /// Another session of the project runs already; a separate worktree is suggested.
    var suggestsWorktree = false

    init(
        session: WorkspaceSession,
        purpose: Purpose,
        newSessionPermissions: SessionPermissionConfiguration = .safeDefault,
        newSessionMemory: MemoryPackConfiguration = .disabled,
        availableAccounts: [CodexAccountDescriptor] = [],
        projectRootPath: String? = nil,
        recentWorkingDirectories: [String] = [],
        deepSeekAccountIDs: Set<AccountID> = [],
        xAIAccountIDs: Set<AccountID> = [],
    ) {
        self.session = session
        self.purpose = purpose
        self.newSessionPermissions = newSessionPermissions
        self.newSessionMemory = newSessionMemory
        self.availableAccounts = availableAccounts
        self.projectRootPath = projectRootPath ?? session.path
        self.recentWorkingDirectories = recentWorkingDirectories
        self.deepSeekAccountIDs = deepSeekAccountIDs
        self.xAIAccountIDs = xAIAccountIDs
        if case .existingSession = purpose {
            accountID = session.accountID
        } else {
            accountID = availableAccounts.first(where: { $0.id == session.accountID })?.id
                ?? availableAccounts.first?.id
                ?? session.accountID
        }
    }

    var isNewChat: Bool {
        if case .newChat = purpose {
            return true
        }
        return false
    }

    var isExistingSession: Bool {
        if case .existingSession = purpose {
            return true
        }
        return false
    }

    var sourceIsActive: Bool {
        if case let .existingSession(reference) = purpose {
            return reference.status.isActivelyRunning
        }
        return false
    }
}
