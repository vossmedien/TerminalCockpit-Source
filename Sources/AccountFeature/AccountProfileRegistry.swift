import CoreDomain
import Foundation
import PersistenceAPI

public actor AccountProfileRegistry {
    private let persistence: any AppPersistence
    private let accountsRoot: URL
    private let fileManager: FileManager
    private let profileRemover: any AccountProfileRemoving
    private let existingLocalCodexHome: URL

    public init(
        persistence: any AppPersistence,
        accountsRoot: URL,
        fileManager: FileManager = .default,
        profileRemover: any AccountProfileRemoving = TrashAccountProfileRemover(),
        existingLocalCodexHome: URL = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".codex", directoryHint: .isDirectory),
    ) {
        self.persistence = persistence
        self.accountsRoot = accountsRoot
        self.fileManager = fileManager
        self.profileRemover = profileRemover
        self.existingLocalCodexHome = existingLocalCodexHome
    }

    public func profiles() async throws -> [PersistedAccountProfile] {
        let profiles = try await persistence.loadAccountProfiles()
        for profile in profiles {
            try prepare(
                location(for: profile),
                validateExistingHome: profile.homeKind != .existingLocal,
            )
        }
        return profiles
    }

    public func add(
        alias: String, now: Date = Date(), usageProvider: AccountUsageProvider = .codex,
    ) async throws -> PersistedAccountProfile {
        let normalized = try Self.normalized(alias)
        let profile = PersistedAccountProfile(
            alias: normalized, createdAt: now, updatedAt: now, usageProvider: usageProvider,
        )
        try prepare(location(for: profile.id))
        try await persistence.upsertAccountProfile(profile)
        return profile
    }

    public func connectExistingLocal(alias: String, now: Date = Date()) async throws -> PersistedAccountProfile {
        let normalized = try Self.normalized(alias)
        let profiles = try await persistence.loadAccountProfiles()
        guard !profiles.contains(where: { $0.homeKind == .existingLocal }) else {
            throw AccountProfileRegistryError.existingLocalAlreadyConnected
        }
        let profile = PersistedAccountProfile(
            alias: normalized, createdAt: now, updatedAt: now, homeKind: .existingLocal,
        )
        let location = location(for: profile)
        try validateExistingLocalHome(location.codexHome)
        try prepare(location)
        try await persistence.upsertAccountProfile(profile)
        return profile
    }

    public func identifyUsageProvider(
        id: AccountID, provider: AccountUsageProvider,
    ) async throws -> PersistedAccountProfile {
        guard var profile = try await persistence.loadAccountProfiles().first(where: { $0.id == id }) else {
            throw AccountProfileRegistryError.notFound
        }
        guard profile.usageProvider == nil else { return profile }
        profile.usageProvider = provider
        profile.updatedAt = Date()
        try await persistence.upsertAccountProfile(profile)
        return profile
    }

    public func rename(
        id: AccountID,
        alias: String,
        now: Date = Date(),
    ) async throws -> PersistedAccountProfile {
        let normalized = try Self.normalized(alias)
        guard var profile = try await persistence.loadAccountProfiles().first(where: { $0.id == id }) else {
            throw AccountProfileRegistryError.notFound
        }
        profile.alias = normalized
        profile.updatedAt = now
        try await persistence.upsertAccountProfile(profile)
        return profile
    }

    public func setWorkReserve(
        id: AccountID, remainingPercent: Int?, now: Date = Date(),
        schedule: AccountReserveScheduleGrant? = nil,
        authorize: (@Sendable () throws -> Void)? = nil,
    ) async throws -> PersistedAccountProfile {
        guard remainingPercent.map({ (0 ... 100).contains($0) }) ?? true else {
            throw AccountProfileRegistryError.invalidWorkReserve
        }
        if let schedule {
            guard let authorize else { throw AccountReservePersistenceError.unsupported }
            return try await persistence.updateAccountWorkReserve(
                id: id, remainingPercent: remainingPercent, updatedAt: now, schedule: schedule, authorize: authorize,
            )
        }
        if let authorize {
            return try await persistence.updateAccountWorkReserve(
                id: id, remainingPercent: remainingPercent, updatedAt: now, authorize: authorize,
            )
        }
        guard var profile = try await persistence.loadAccountProfiles().first(where: { $0.id == id }) else {
            throw AccountProfileRegistryError.notFound
        }
        profile.workReservePercent = remainingPercent
        profile.updatedAt = now
        try await persistence.upsertAccountProfile(profile)
        return profile
    }

    public func remove(id: AccountID) async throws {
        guard try await persistence.loadAccountProfiles().contains(where: { $0.id == id }) else {
            throw AccountProfileRegistryError.notFound
        }
        try await persistence.removeAccountProfile(id)
        let root = location(for: id).root
        if fileManager.fileExists(atPath: root.path) {
            try profileRemover.remove(at: root)
        }
    }

    public func location(for id: AccountID) -> AccountProfileLocation {
        let root = accountsRoot.appending(path: id.rawValue.uuidString, directoryHint: .isDirectory)
        return AccountProfileLocation(
            root: root,
            codexHome: root.appending(path: "CodexHome", directoryHint: .isDirectory),
            logs: root.appending(path: "Logs", directoryHint: .isDirectory),
        )
    }

    public func location(for profile: PersistedAccountProfile) -> AccountProfileLocation {
        let isolated = location(for: profile.id)
        guard profile.homeKind == .existingLocal else { return isolated }
        return AccountProfileLocation(
            root: isolated.root,
            codexHome: existingLocalCodexHome,
            logs: isolated.logs,
            homeKind: .existingLocal,
        )
    }
}

public protocol AccountProfileRemoving: Sendable {
    func remove(at url: URL) throws
}

public struct TrashAccountProfileRemover: AccountProfileRemoving {
    public init() {}

    public func remove(at url: URL) throws {
        var trashedURL: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashedURL)
    }
}

private extension AccountProfileRegistry {
    func prepare(_ location: AccountProfileLocation, validateExistingHome: Bool = true) throws {
        let directories = [accountsRoot, location.root, location.logs]
            + (location.homeKind == .isolated ? [location.codexHome] : [])
        for directory in directories {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700],
            )
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        if location.homeKind == .existingLocal, validateExistingHome {
            try validateExistingLocalHome(location.codexHome)
        }
    }

    func validateExistingLocalHome(_ home: URL) throws {
        guard home.path == existingLocalCodexHome.path,
              home.path == home.resolvingSymlinksInPath().path,
              home.path != accountsRoot.path,
              !home.path.hasPrefix(accountsRoot.path + "/")
        else { throw AccountProfileRegistryError.existingLocalUnavailable }
        let metadata = try fileManager.attributesOfItem(atPath: home.path)
        guard metadata[.type] as? FileAttributeType == .typeDirectory else {
            throw AccountProfileRegistryError.existingLocalUnavailable
        }
    }

    static func normalized(_ alias: String) throws -> String {
        let value = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw AccountProfileRegistryError.emptyAlias }
        guard value.count <= 80 else { throw AccountProfileRegistryError.aliasTooLong }
        return value
    }
}

public enum AccountProfileRegistryError: LocalizedError, Equatable, Sendable {
    case invalidWorkReserve
    case aliasTooLong
    case emptyAlias
    case notFound
    case existingLocalAlreadyConnected
    case existingLocalUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidWorkReserve: String(
                localized: "Die Arbeitsreserve muss zwischen 0 und 100 Prozent liegen.",
                bundle: .main,
            )
        case .aliasTooLong: String(localized: "Der Alias darf höchstens 80 Zeichen lang sein.", bundle: .main)
        case .emptyAlias: String(localized: "Bitte einen Account-Alias eingeben.", bundle: .main)
        case .notFound: String(localized: "Das Accountprofil wurde nicht gefunden.", bundle: .main)
        case .existingLocalAlreadyConnected: String(
                localized: "Das lokale Codex-Home ist bereits verbunden.",
                bundle: .main,
            )
        case .existingLocalUnavailable: String(localized: "Das lokale Codex-Home ist nicht verfügbar.", bundle: .main)
        }
    }
}
