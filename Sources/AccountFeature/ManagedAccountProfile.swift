import CodexAPI
import CoreDomain
import Foundation
import PersistenceAPI

public struct AccountProfileLocation: Equatable, Sendable {
    public let root: URL
    public let codexHome: URL
    public let logs: URL
    public let homeKind: CodexHomeKind

    public init(root: URL, codexHome: URL, logs: URL, homeKind: CodexHomeKind = .isolated) {
        self.root = root
        self.codexHome = codexHome
        self.logs = logs
        self.homeKind = homeKind
    }
}

public struct ManagedAccountProfile: Equatable, Sendable, Identifiable {
    public let id: AccountID
    public var alias: String
    public let location: AccountProfileLocation
    public var status: CodexAccountStatus
    public let usageProvider: AccountUsageProvider?
    public let homeKind: CodexHomeKind
    public var workReservePercent: Int?

    public init(
        id: AccountID,
        alias: String,
        location: AccountProfileLocation,
        status: CodexAccountStatus,
        usageProvider: AccountUsageProvider? = nil,
        homeKind: CodexHomeKind = .isolated,
        workReservePercent: Int? = nil,
    ) {
        self.id = id
        self.alias = alias
        self.location = location
        self.status = status
        self.usageProvider = usageProvider
        self.homeKind = homeKind
        self.workReservePercent = workReservePercent
    }

    /// A stable, non-secret discriminator for UI locations where aliases may be duplicated.
    public var shortProfileIdentifier: String {
        String(id.rawValue.uuidString.prefix(8)).uppercased()
    }
}

public protocol AccountRuntimeManaging: Sendable {
    func bootstrap() async
    func accounts() async -> [ManagedAccountProfile]
    func addAccount(alias: String) async throws -> ManagedAccountProfile
    func connectExistingLocalAccount(alias: String) async throws -> ManagedAccountProfile
    func addDeepSeekAccount(alias: String, apiKey: String) async throws -> ManagedAccountProfile
    func xAIModels(apiKey: String) async throws -> [CodexModelOption]
    func addXAIAccount(alias: String, apiKey: String, selectedModel: String) async throws -> ManagedAccountProfile
    func renameAccount(id: AccountID, alias: String) async throws
    func setWorkReserve(id: AccountID, remainingPercent: Int?) async throws
    func setWorkReserve(
        id: AccountID, remainingPercent: Int?, authorize: @escaping @Sendable () throws -> Void,
    ) async throws
    func setWorkReserve(
        id: AccountID, remainingPercent: Int?, schedule: AccountReserveScheduleGrant,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws
    func removeAccount(id: AccountID) async throws
    func refreshStatus(id: AccountID) async -> CodexAccountStatus
    func startBrowserLogin(id: AccountID) async throws -> CodexAccountLoginChallenge
    func startDeviceCodeLogin(id: AccountID) async throws -> CodexAccountLoginChallenge
    func waitForLogin(id: AccountID, loginID: String) async -> CodexAccountLoginCompletion
    func cancelLogin(id: AccountID, loginID: String) async throws
    func logout(id: AccountID) async throws
    func runSystemCheck(id: AccountID) async throws -> CodexDoctorReport
    /// Moves the account app-servers to another Codex build.
    func moveAppServers(to executable: URL) async -> AppServerMoveCount
}

/// How many account app-servers moved to a new Codex build, and how many follow on a later check.
public struct AppServerMoveCount: Equatable, Sendable {
    public var moved = 0
    public var busy = 0

    public init(moved: Int = 0, busy: Int = 0) {
        self.moved = moved
        self.busy = busy
    }
}

public extension AccountRuntimeManaging {
    func setWorkReserve(
        id _: AccountID, remainingPercent _: Int?, schedule _: AccountReserveScheduleGrant,
        authorize _: @escaping @Sendable () throws -> Void,
    ) async throws {
        throw AccountWorkReserveError.unavailable
    }

    func setWorkReserve(
        id _: AccountID, remainingPercent _: Int?, authorize _: @escaping @Sendable () throws -> Void,
    ) async throws {
        throw AccountWorkReserveError.unavailable
    }

    func moveAppServers(to _: URL) async -> AppServerMoveCount {
        AppServerMoveCount()
    }

    func setWorkReserve(id _: AccountID, remainingPercent _: Int?) async throws {
        throw AccountWorkReserveError.unavailable
    }

    func connectExistingLocalAccount(alias _: String) async throws -> ManagedAccountProfile {
        throw AccountProviderSetupError.unavailable
    }

    func addDeepSeekAccount(alias _: String, apiKey _: String) async throws -> ManagedAccountProfile {
        throw AccountProviderSetupError.unavailable
    }

    func xAIModels(apiKey _: String) async throws -> [CodexModelOption] {
        throw AccountProviderSetupError.unavailable
    }

    func addXAIAccount(
        alias _: String, apiKey _: String, selectedModel _: String,
    ) async throws -> ManagedAccountProfile {
        throw AccountProviderSetupError.unavailable
    }
}

public enum AccountWorkReserveError: LocalizedError, Sendable {
    case unavailable

    public var errorDescription: String? {
        String(localized: "Die Arbeitsreserve ist für diesen Account nicht verfügbar.", bundle: .main)
    }
}

public enum AccountProviderSetupError: LocalizedError, Sendable {
    case unavailable

    public var errorDescription: String? {
        String(localized: "Die Anbieter-Einrichtung ist nicht verfügbar.", bundle: .main)
    }
}
